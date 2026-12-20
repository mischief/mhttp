-- SPDX-License-Identifier: ISC
-- mhttpx end to end: sites, paths, http and https listeners, the master
-- and its worker, SIGHUP reload and SIGTERM. The daemon runs in a child
-- process.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path
if os.getenv("MHTTP_CPATH") then
	package.cpath = os.getenv("MHTTP_CPATH") .. "/?.so;" .. package.cpath
end

local tap = require("tap")
local posix = require("mhttp.io.posix")
local server = require("mhttp.server")
local client = require("mhttp.client")
local daemon = require("mhttpx.daemon")
local unistd = require("posix.unistd")
local signal = require("posix.signal")
local wait = require("posix.sys.wait")
local ptime = require("posix.time")

local function free_port()
	local l = assert(posix.listen("127.0.0.1", 0))
	local p = l:port()
	l:close()
	return p
end

local function sleep(s)
	ptime.nanosleep({ tv_sec = math.floor(s), tv_nsec = math.floor((s % 1) * 1e9) })
end

local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p " .. dir .. "/www/nlos " .. dir .. "/acme"))
local function put(name, data)
	local f = assert(io.open(dir .. "/" .. name, "wb"))
	f:write(data)
	f:close()
end
put("www/index.html", "home\n")
put("www/nlos/app.wasm", "\0asm")
put("acme/token", "proof")

-- The tests run from the source root. The daemon gets absolute paths.
local certs = assert(unistd.getcwd()) .. "/test/certs/"

-- Checks the config loader on one bad config.
local function bad(text, want, name)
	put("bad.lua", text)
	local cfg, err = daemon.load(dir .. "/bad.lua")
	tap.ok(not cfg and tostring(err):find(want, 1, true), name .. ": " .. tostring(err))
end
bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { host = "a", prxy = "http://x" } } }]],
	"unknown field prxy", "unknown field")
tap.ok(daemon.line({ time = 0, host = "", method = "GET", target = "/", version = "1.1",
	status = 200, bytes = 0, duration = 0 }):find('Z %- %- "GET'), "an empty Host logs as -")
bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { host = "a", proxy = "x", static = "/" } } }]],
	"one action", "two actions")
bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { host = "a", before = 403 } } }]],
	"before must be a function", "before not a function")
bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { host = "a", status = 200 },
	{ host = "A", status = 201 } } }]], "in two sites", "duplicate host")
bad([[return { listen = { https = "127.0.0.1:1" }, sites = {} }]], "https needs certs", "no certs")
bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { status = 200 } } }]], "no host", "no host")

-- An upstream that echoes what it got.
local up_port = free_port()
local up_pid = assert(unistd.fork())
if up_pid == 0 then
	local l = assert(posix.listen("127.0.0.1", up_port))
	local srv = server.new({ handler = function(req, res)
		local subj = req.headers:get("x-client-subject")
		res:send(200, ("%s %s xff=%s proto=%s host=%s%s"):format(req.method, req.target,
			req.headers:get("x-forwarded-for") or "", req.headers:get("x-forwarded-proto") or "",
			req.headers:get("host") or "", subj and " subject=" .. subj or ""))
	end })
	while true do
		local s = l:accept()
		if s then
			srv:serve(s)
		end
	end
end

-- The same upstream on a unix socket.
local sock = dir .. "/up.sock"
local unix_pid = assert(unistd.fork())
if unix_pid == 0 then
	local socket = require("posix.sys.socket")
	local fd = assert(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	assert(socket.bind(fd, { family = socket.AF_UNIX, path = sock }))
	assert(socket.listen(fd, 16))
	local srv = server.new({ handler = function(req, res)
		res:send(200, ("unix %s host=%s"):format(req.target, req.headers:get("host") or ""))
	end })
	while true do
		local c = socket.accept(fd)
		if c then
			srv:serve(posix.stream(c))
		end
	end
end

-- A handler module, loaded by name.
put("mhttpx_test_app.lua", [[
return { new = function(env)
	local hits = env.metrics:counter("test_app_hits_total", "hits")
	return function(req, res)
		hits:inc()
		return res:send(200, (env.config.greeting or "module") .. " " .. req.path .. " " .. type(env.spawn))
	end
end }
]])
package.path = dir .. "/?.lua;" .. package.path

local port, sport, mport = free_port(), free_port(), free_port()
local conf = dir .. "/mhttpx.lua"
local function config(note)
	put("mhttpx.lua", ([[
local up = "http://127.0.0.1:%d"
local isolate = {
	["Cross-Origin-Opener-Policy"] = "same-origin",
	["Cross-Origin-Embedder-Policy"] = "require-corp",
}
return {
	access_log = %q,
	drain = 2,
	max_conns = 10,
	trust_forwarded = { "unix" },
	listen = {
		http = { "127.0.0.1:%d", { "unix:" .. %q, mode = "0600" } },
		https = %s,
		metrics = "127.0.0.1:%d",
	},
	certs = { { %q, %q } },
	tls = { client_auth = "optional", ca = %q },
	acme = %q,
	default = 404,
	sites = {
		{ host = "app.test", proxy = up },
		{ host = "cert.test", http = "serve", proxy = up,
			request_headers = { ["X-Client-Subject"] = false },
			before = function(req)
				local t = req.stream_info and req.stream_info.tls
				local s = t and t.peer and t.peer.subject
				if s then req.headers:set("X-Client-Subject", s) end
			end,
			["/admin/*"] = { before = function(req)
				if not req.headers:has("x-client-subject") then return 403 end
			end },
		},
		{ host = { "files.test", "www.files.test" },
			static = %q,
			["/nlos/*"] = { headers = isolate },
			["/nlos/*.wasm"] = { headers = { ["Content-Type"] = "application/wasm" } },
			["/api/*"] = { proxy = up },
			["/api/exact"] = { status = 200, body = "exact" },
			["/api/*/deeper/*"] = { status = 200, body = "deeper" },
			["/quiet/*"] = { status = 200, body = "shh", log = false },
		},
		{ host = "*.wild.test", status = 200, body = "wild" },
		{ host = "*.test", status = 200, body = "any test" },
		{ host = "one.wild.test", status = 200, body = "exact wins" },
		{ host = "plain.test", https = false, status = 200, body = "plain" },
		{ host = "both.test", http = "serve", status = 200, body = "both" },
		{ host = "note.test", status = 200, body = %q, log = %q },
		{ host = "logfn.test", status = 200, body = "x",
			log = function(e) return "FN " .. e.site .. " " .. e.status end },
		{ host = "cfg.test", handler = { module = "mhttpx_test_app", greeting = "hey" } },
		{ host = "unix.test", proxy = "unix:" .. %q },
		{ host = "fn.test", handler = function(req, res) return res:send(200, "fn " .. req.path) end },
		{ host = "mod.test", ["/app/*"] = { handler = "mhttpx_test_app" } },
		{ host = "check.test", proxy = up,
			before = function(req)
				if req.headers:get("x-block") then return 418 end
			end,
			["/api/*"] = { before = function(req)
				if not (req.headers:get("cookie") or ""):find("ok=1", 1, true) then
					return 403, "no cookie\n", { ["X-Why"] = "cookie" }
				end
			end },
			["/open/*"] = { before = false, status = 200, body = "open" },
			["/movies/*"] = { proxy = up, before = false, strip = true, rewrite = "/media/video" },
		},
	},
}
]]):format(up_port, dir .. "/access.log", port, dir .. "/front.sock",
		("%q"):format("127.0.0.1:" .. sport), mport,
		certs .. "server.pem", certs .. "server.key", certs .. "ca.pem", dir .. "/acme", dir .. "/www", note, dir .. "/note.log", sock))
end
config("first")
local cfg, lerr = daemon.load(conf)
tap.ok(cfg, "the test config loads: " .. tostring(lerr))

-- Warnings come back on a pipe, since unveil hides files from the worker.
local warn_r, warn_w = assert(unistd.pipe())
local pid = assert(unistd.fork())
if pid == 0 then
	unistd.close(warn_r)
	daemon.warn = function(msg)
		unistd.write(warn_w, msg .. "\n")
	end
	local ok = daemon.run(conf)
	unistd._exit(ok and 0 or 1)
end

local c = client.new({ timeout = 5, tls = { verify = false } })
local function get(scheme, host, path)
	local p = scheme == "https" and sport or port
	for _ = 1, 50 do
		local res, err = c:request({ url = ("%s://127.0.0.1:%d%s"):format(scheme, p, path),
			headers = { { "Host", host } } })
		if res or err.kind ~= "connect" then
			return res, err
		end
		sleep(0.1)
	end
end
-- The site tests go over https.
local S = "https"

tap.try("mhttpx", function()
	local res = assert(get(S, "app.test", "/x?y=1"))
	tap.is(res.body, ("GET /x?y=1 xff=127.0.0.1 proto=%s host=app.test"):format(S), "proxy")
	res = assert(get(S, "APP.test:443", "/"))
	tap.is(res.status, 200, "host match ignores case and port")
	tap.is(assert(get(S, "files.test", "/")).body, "home\n", "static")
	tap.is(assert(get(S, "www.files.test", "/")).body, "home\n", "second host of a site")

	res = assert(get(S, "files.test", "/nlos/app.wasm"))
	tap.is(res.headers:get("content-type"), "application/wasm", "the most specific header wins")
	tap.is(res.headers:get("cross-origin-opener-policy"), "same-origin", "headers add up")
	res = assert(get(S, "app.test", "/nlos/x"))
	tap.is(res.headers:get("cross-origin-opener-policy"), nil, "paths stay in their site")

	tap.ok(assert(get(S, "files.test", "/api/z")).body:find("^GET /api/z "), "a path beats the site")
	tap.is(assert(get(S, "files.test", "/api/exact")).body, "exact", "an exact path wins")
	tap.is(assert(get(S, "files.test", "/api/a/deeper/b")).body, "deeper", "longer pattern wins")

	tap.is(assert(get(S, "one.wild.test", "/")).body, "exact wins", "exact host beats wildcard")
	tap.is(assert(get(S, "two.wild.test", "/")).body, "wild", "longer wildcard wins")
	tap.is(assert(get(S, "x.test", "/")).body, "any test", "wildcard")
	tap.is(assert(get(S, "nowhere.example", "/")).status, 404, "default")
	tap.is(assert(get(S, "note.test", "/")).body, "first", "before reload")
	tap.is(assert(get(S, "unix.test", "/u?v=1")).body, "unix /u?v=1 host=unix.test", "unix socket upstream")
	tap.is(assert(get(S, "fn.test", "/z")).body, "fn /z", "handler function")

	-- before passes the client certificate subject, never the client's own.
	local function sget(cl, scheme, path)
		local p = scheme == "https" and sport or port
		return assert(cl:request({ url = ("%s://127.0.0.1:%d%s"):format(scheme, p, path),
			headers = { { "Host", "cert.test" }, { "X-Client-Subject", "/CN=mallory" } } }))
	end
	res = sget(c, "https", "/s")
	tap.ok(not res.body:find("subject="), "no certificate, no subject: " .. res.body)
	tap.ok(not sget(c, "http", "/s").body:find("subject="), "no subject over http")
	tap.is(sget(c, "https", "/admin/x").status, 403, "a forged subject does not pass a before")
	local cc = client.new({ timeout = 5, tls = { verify = false, cert = certs .. "client.pem",
		key = certs .. "client.key" } })
	res = sget(cc, "https", "/s")
	tap.ok(res.body:find("subject=/CN=alice", 1, true), "the client certificate subject: " .. res.body)
	tap.is(sget(cc, "https", "/admin/x").status, 200, "a certificate passes the path before")
	cc:close()
	local ures = assert(c:request({ url = "http://both.test/u", unix = dir .. "/front.sock",
		headers = { { "X-Forwarded-For", "203.0.113.9" } } }))
	tap.is(ures.body, "both", "a unix socket listener")
	local st = require("posix.sys.stat").stat(dir .. "/front.sock")
	tap.is(st and ("%o"):format(st.st_mode & 511), "600", "the socket file mode")
	tap.is(assert(get(S, "mod.test", "/app/q")).body, "module /app/q function", "handler module")
	tap.is(assert(get(S, "cfg.test", "/c")).body, "hey /c function", "handler config")
	tap.is(assert(get(S, "files.test", "/quiet/a")).body, "shh", "quiet path")
	tap.is(assert(get(S, "logfn.test", "/")).body, "x", "log function site")

	local function cget(path, h)
		h[#h + 1] = { "Host", "check.test" }
		return assert(c:request({ url = ("https://127.0.0.1:%d%s"):format(sport, path), headers = h }))
	end
	tap.is(cget("/x", {}).status, 200, "before lets a request through")
	tap.is(cget("/x", { { "X-Block", "1" } }).status, 418, "a site before answers")
	res = cget("/api/q", {})
	tap.is(res.status, 403, "a path before answers")
	tap.is(res.body, "no cookie\n", "before gives the body")
	tap.is(res.headers:get("x-why"), "cookie", "before gives headers")
	res = cget("/api/q", { { "Cookie", "a=b; ok=1" } })
	tap.ok(res.status == 200 and res.body:find("^GET /api/q"), "before passes to the proxy of the site")
	tap.is(cget("/api/q", { { "Cookie", "ok=1" }, { "X-Block", "1" } }).status, 418,
		"site befores run first")
	tap.is(cget("/open/q", { { "X-Block", "1" } }).body, "open", "before = false drops them")
	res = cget("/movies/a.mkv?t=1", {})
	tap.ok(res.body:find("^GET /media/video/a%.mkv%?t=1 "), "the upstream gets the rewrite")
	-- Rotation: the next line goes to a new file.
	assert(os.rename(dir .. "/access.log", dir .. "/access.log.0"))
	bad([[return { listen = { http = "127.0.0.1:1" }, sites = { { host = "a", handler = "no.such.mod" } } }]],
		"no module no.such.mod", "missing handler module")

	res = assert(get("http", "files.test", "/a?b=c"))
	tap.is(res.status, 301, "http redirects")
	tap.is(res.headers:get("location"), ("https://files.test:%d/a?b=c"):format(sport),
		"redirect keeps the https port and target")
	tap.is(assert(get("http", "nowhere.example", "/")).status, 301, "default redirects")
	res = assert(get("http", "files.test:", "/e"))
	tap.is(res.headers:get("location"), ("https://files.test:%d/e"):format(sport),
		"a Host with an empty port")
	-- Through a client proxy the target is in absolute form.
	local pc = client.new({ timeout = 5, proxy = ("http://127.0.0.1:%d"):format(port) })
	res = assert(pc:request({ url = "http://files.test/a?b=c" }))
	tap.is(res.headers:get("location"), ("https://files.test:%d/"):format(sport),
		"an absolute-form target does not follow the host in a redirect")
	pc:close()
	tap.is(assert(get("http", "plain.test", "/")).body, "plain", "https = false serves http")
	tap.is(assert(get("https", "plain.test", "/")).status, 404, "https = false is not on https")
	tap.is(assert(get("http", "both.test", "/")).body, "both", "http = \"serve\"")
	tap.is(assert(get("https", "both.test", "/")).body, "both", "and https")
	tap.is(assert(get("http", "files.test", "/.well-known/acme-challenge/token")).body, "proof",
		"acme directory")

	local mres = assert(c:request({ url = ("http://127.0.0.1:%d/metrics"):format(mport) }))
	local text = mres.body
	local function has(line, name)
		tap.ok(text:find(line, 1, true), name .. ": " .. line)
	end
	has(('mhttpx_requests_total{site="app.test",scheme="%s",code="2xx"} 3'):format(S), "site metrics")
	has(('mhttpx_requests_total{site="default",scheme="%s",code="4xx"} 2'):format(S), "default site")
	has('mhttp_proxy_upstream_errors_total', "proxy metrics registered")
	has("test_app_hits_total 2", "a handler module's own metric")
	has("mhttpx_connections_max 10", "connection gauge")
	tap.is(assert(c:request({ url = ("http://127.0.0.1:%d/other"):format(mport) })).status, 404,
		"the metrics listener serves only /metrics")

	-- 9 or more of 10 connections in use give a warning.
	local idle = {}
	for i = 1, 9 do
		idle[i] = assert(posix.connect("127.0.0.1", port))
	end
	unistd.close(warn_w)
	local ok_poll = require("posix.poll").rpoll(warn_r, 3000)
	local warning = ok_poll == 1 and unistd.read(warn_r, 256):match("^[^\n]*") or nil
	-- The client keeps its own connections open too.
	local n = tonumber((warning or ""):match("^(%d+) of 10 connections in use$"))
	tap.ok(n and n >= 9, "warning near the connection limit: " .. tostring(warning))
	for _, s in ipairs(idle) do
		s:close()
	end
	c:close()

	config("second")
	signal.kill(pid, signal.SIGHUP)
	local body
	for _ = 1, 50 do
		sleep(0.1)
		c:close()
		local r = get(S, "note.test", "/")
		body = r and r.body
		if body == "second" then
			break
		end
	end
	tap.is(body, "second", "SIGHUP loads the new config")

	local function slurp(name)
		local f = io.open(dir .. "/" .. name)
		local t = f and f:read("a") or ""
		if f then
			f:close()
		end
		return t
	end
	local newer = slurp("access.log")
	tap.ok(newer:find("note.test", 1, true) == nil and #newer > 0, "a new file after rotation")
	local logtext = slurp("access.log.0") .. newer
	tap.ok(logtext:find('"GET /x%?y=1 HTTP/1%.1" 200 %d+ [%d.]+\n'), "access log with bytes")
	tap.ok(logtext:find('"GET /movies/a%.mkv%?t=1 HTTP/1%.1" 200'), "access log has the original target")
	tap.ok(not logtext:find("/quiet/", 1, true), "log = false on a path")
	tap.ok(logtext:find("\nFN logfn.test 200\n", 1, true), "a log function")
	tap.ok(logtext:find(" 203.0.113.9 both.test ", 1, true), "trust_forwarded on a unix socket")
	tap.ok(not logtext:find("note.test", 1, true), "a site with its own log")
	local nf = io.open(dir .. "/note.log")
	local notes = nf and nf:read("a") or ""
	if nf then
		nf:close()
	end
	tap.ok(notes:find('"GET / HTTP/1.1" 200', 1, true), "the site log file")
	tap.ok(io.open(dir .. "/access.log.0"), "the rotated file stays")
end)

c:close()
signal.kill(pid, signal.SIGTERM)
local done = false
for _ = 1, 50 do
	local p = wait.wait(pid, wait.WNOHANG)
	if p == pid then
		done = true
		break
	end
	sleep(0.1)
end
tap.ok(done, "SIGTERM stops the master")
tap.ok(not io.open(dir .. "/front.sock"), "the master removes its socket file")
if not done then
	signal.kill(pid, signal.SIGKILL)
end
for _, p in ipairs({ up_pid, unix_pid }) do
	signal.kill(p, signal.SIGKILL)
	wait.wait(p)
end
os.execute("rm -rf " .. dir)
tap.done()
