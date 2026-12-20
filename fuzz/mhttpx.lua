-- SPDX-License-Identifier: ISC
-- Client bytes into the mhttpx rules (http or https, X-Forwarded-For
-- trusted or not), upstream bytes into its proxy. Output both ways must
-- parse, an http to https redirect keeps the host, and access log lines
-- keep their fields. Input: a byte for the piece sizes, a mode byte,
-- the client bytes, "\0UP\0", the upstream bytes.
local server = require("mhttp.server")
local client = require("mhttp.client")
local parse = require("mhttp.parse")
local url = require("mhttp.url")
local metrics = require("mhttp.metrics")
local rules = require("mhttpx.rules")
local daemon = require("mhttpx.daemon")
local unistd = require("posix.unistd")
local lib = require("fuzz.lib")

local base = (os.getenv("TMPDIR") or "/tmp") .. "/mhttp-fuzz-mhttpx-" .. unistd.getpid()
assert(os.execute(("rm -rf '%s' && mkdir -p '%s/www/sub' '%s/acme'"):format(base, base, base)))
for name, data in pairs({ ["www/index.html"] = "home", ["www/sub/a.txt"] = "a", ["acme/tok"] = "proof" }) do
	local f = assert(io.open(base .. "/" .. name, "wb"))
	f:write(data)
	f:close()
end

local up_pieces, ups
local function cfg(trust)
	return {
		listen = { http = { "127.0.0.1:80" }, https = { "127.0.0.1:8443" } },
		https_port = 8443,
		acme = base .. "/acme",
		trust_forwarded = trust,
		default = 421,
		sites = {
			{ host = { "app.test", "*.app.test" }, proxy = "http://up.test:8080",
				request_headers = { ["X-Drop"] = false, ["X-Added"] = "1" },
				headers = { ["Strict-Transport-Security"] = "max-age=60" },
				["/api/*"] = { proxy = { url = "http://up.test:8081", idle = 5 }, strip = true,
					rewrite = "/base" },
				["/ws"] = { proxy = "unix:/nonexistent/up.sock" },
				-- A before that refuses on a field and sets one from the request.
				["/auth/*"] = { request_headers = { ["X-User"] = false }, before = function(req)
					local c = req.headers:get("cookie")
					if not c then
						return 401, "no\n", { ["WWW-Authenticate"] = "Cookie" }
					end
					req.headers:set("X-User", c:match("u=([%w]+)") or "-")
				end },
				["/auth/open"] = { before = false },
			},
			{ host = "files.test", http = "serve", static = { root = base .. "/www", list = true },
				["/go/*"] = { redirect = "https://{host}/to" },
				["/gone"] = { redirect = { to = "/elsewhere", status = 308 } },
				["/quiet"] = { status = 204, log = false },
				["/fn/*"] = { handler = function(req, res)
					return res:send(200, req.route_path or "-")
				end, strip = true },
			},
			{ host = "*.wild.test", https = false, status = 200, body = "wild" },
			{ host = "plain.test", https = false, status = 200, body = "plain" },
		},
	}
end

local env = {
	metrics = metrics.new(),
	client = client.new({
		connect = function(host, port, o)
			local st = lib.stream(up_pieces)
			ups[#ups + 1] = st
			return st
		end,
		timeout = math.huge,
		max_idle = 32,
	}),
	spawn = function(fn)
		fn()
	end,
	on_error = function() end,
}

local handlers = {}
for _, trust in ipairs({ false, { "192.0.2.1" } }) do
	local c = cfg(trust or nil)
	for _, kind in ipairs({ "http", "https" }) do
		handlers[#handlers + 1] = rules.compile(c, daemon.env(c, kind, env))
	end
end

local LOG = '^%d+%-%d+%-%d+T[%d:]+Z %S+ %S+ "%S+ %S+ HTTP/%S+" %d+ %d+ %d+%.%d+\n$'

local methods, handler, lines, redirects
local srv = server.new({
	handler = function(req, res)
		methods[#methods + 1] = req.method
		local ok, err = xpcall(handler, debug.traceback, req, res)
		local line = daemon.line({
			time = os.time(), client = req.client or req.peer and req.peer.addr,
			host = req.headers:get("host"), method = req.method, target = req.target,
			version = req.version or "1.1", status = res.status or 0,
			bytes = res.bytes or 0, duration = 0.001,
		})
		lines[#lines + 1] = line
		local loc = res.headers:get("location")
		if loc and res.status == 301 then
			redirects[#redirects + 1] = { loc = loc, host = req.site_host }
		end
		if not ok then
			error(err, 0)
		end
	end,
	on_error = function(err)
		error(err, 0)
	end,
})

-- Checks what the proxy sent upstream on one connection.
local function check_upstream(st)
	local p = parse.new("request")
	p:feed(st:output())
	p:eof()
	while true do
		local ev, err = p:next()
		if err then
			if err == parse.EOF or err.code == "truncated" or err.code == "closed" then
				return
			end
			error(("proxy output does not parse: %s: %q"):format(err.message, st:output():sub(1, 500)), 0)
		end
		if not ev or (ev.type == "done" and ev.tunnel) then
			return
		end
		if ev.type == "head" then
			assert(not ev.headers:has("x-drop"), "a dropped request field went upstream")
			local u = (ev.target or ""):find("^/auth/") and ev.headers:get("x-user")
			assert(not u or u:find("^[%w%-]+$"), "a forged X-User went upstream")
			-- After a 101 the rest is tunnel data.
			if ev.upgrade then
				return
			end
		end
	end
end

return function(s)
	if #s < 2 then
		return
	end
	local mode = s:byte(2)
	local down, up = s:sub(3), ""
	local cut = down:find("\0UP\0", 1, true)
	if cut then
		down, up = down:sub(1, cut - 1), down:sub(cut + 4)
	end
	handler = handlers[mode % #handlers + 1]
	methods, lines, redirects, ups = {}, {}, {}, {}
	up_pieces = lib.pieces(up, mode)
	local st = lib.stream(lib.pieces(down, s:byte(1)))
	srv:serve(st)
	env.client:close()
	lib.responses(st:output(), methods)
	for _, u in ipairs(ups) do
		check_upstream(u)
	end
	for _, l in ipairs(lines) do
		assert(l:find(LOG), ("bad access log line: %q"):format(l))
	end
	for _, r in ipairs(redirects) do
		local u = url.parse(r.loc)
		local host = r.host:gsub("^%[(.*)%]$", "%1")
		assert(u and u.host == host, ("redirect leaves the host %q: %q"):format(r.host, r.loc))
	end
	env.metrics:render()
end
