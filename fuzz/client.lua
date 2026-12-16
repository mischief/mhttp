-- SPDX-License-Identifier: ISC
-- Upstream bytes into mhttp.client, with redirects. What the client
-- writes must parse as requests, and credentials must not reach another
-- origin. Input: a byte for the piece sizes, a mode byte, then the
-- bytes that every new connection reads in turn.
local client = require("mhttp.client")
local parse = require("mhttp.parse")
local lib = require("fuzz.lib")

local pieces, conns
local c = client.new({
	connect = function(host, port, o)
		local st = lib.stream(pieces)
		st.host, st.port, st.tls = host, port, o and o.tls
		conns[#conns + 1] = st
		return st
	end,
	timeout = math.huge,
})

-- Checks what the client wrote on one connection.
local function check_requests(st)
	local p = parse.new("request")
	p:feed(st:output())
	p:eof()
	while true do
		local ev, err = p:next()
		if err then
			if err == parse.EOF or err.code == "truncated" then
				return
			end
			error(("client output does not parse: %s: %q"):format(err.message, st:output():sub(1, 500)), 0)
		end
		if not ev then
			return
		end
		if ev.type == "head" and st.host ~= "origin.test" then
			for _, f in ipairs({ "authorization", "cookie", "proxy-authorization" }) do
				assert(not ev.headers:has(f), f .. " went to another origin")
			end
		end
	end
end

local METHODS = { "GET", "HEAD", "POST", "PUT" }

return function(s)
	if #s < 2 then
		return
	end
	local mode = s:byte(2)
	pieces, conns = lib.pieces(s:sub(3), s:byte(1)), {}
	local method = METHODS[mode % 4 + 1]
	local req = {
		url = (mode & 4 ~= 0 and "https" or "http") .. "://origin.test/start?q=1",
		method = method,
		headers = { { "Authorization", "Bearer t" }, { "Cookie", "c=1" } },
		body = (method == "POST" or method == "PUT") and "body" or nil,
		follow = mode >> 4 & 3,
		stream = mode & 8 ~= 0,
		max_body = mode & 64 ~= 0 and 16 or nil,
	}
	local res = c:request(req)
	if res and req.stream then
		while res:read() do
		end
	end
	-- A second request may take a pooled connection.
	c:request({ url = "http://origin.test/again", follow = 1 })
	c:close()
	for _, st in ipairs(conns) do
		check_requests(st)
	end
end
