-- SPDX-License-Identifier: ISC
-- The replies that the server makes itself, and the error_reply hook.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local server = require("mhttp.server")
local parse = require("mhttp.parse")

-- A stream in memory: gives the input, then end ("eof" or "timeout").
local function stream(input, last)
	local s = { out = {} }
	function s:read()
		if input then
			local d = input
			input = nil
			return d
		end
		return nil, last or "eof"
	end
	function s:write(d)
		self.out[#self.out + 1] = d
		return true
	end
	function s:close()
		return true
	end
	function s:info()
		return { peer = { family = 2, addr = "192.0.2.1", port = 40000 } }
	end
	return s
end

-- Serves input and returns the first response, with its body.
local function run(opts, input, last)
	local errs = {}
	opts.on_error = opts.on_error or function(err)
		errs[#errs + 1] = tostring(err)
	end
	opts.handler = opts.handler or function(req, res)
		if req.path == "/boom" then
			error("boom")
		elseif req.path == "/none" then
			return
		end
		return res:send(200, "ok")
	end
	local st = stream(input, last)
	server.new(opts):serve(st)
	local p = parse.new("response")
	p:feed(table.concat(st.out))
	p:eof()
	local res, body = nil, {}
	while true do
		local ev, err = p:next()
		if not ev or err then
			break
		end
		if ev.type == "head" then
			res = ev
		elseif ev.type == "data" then
			body[#body + 1] = ev.data
		elseif ev.type == "done" then
			break
		end
	end
	if res then
		res.body = table.concat(body)
	end
	return res, errs
end

local seen
local function json(e)
	seen = e
	return ('{"error":%q}'):format(e.message), { { "Content-Type", "application/json" } }
end

-- Without the hook: plain text, as before.
local res = run({}, "GET / HTTP/2.0\r\nHost: h\r\n\r\n")
tap.is(res and res.status, 505, "a bad version gives 505")
tap.is(res and res.headers:get("content-type"), "text/plain; charset=utf-8", "plain text without a hook")

-- The server's own replies carry Date and Server, as handler replies do.
res = run({ name = "t/1" }, "GET / HTTP/2.0\r\nHost: h\r\n\r\n")
tap.ok(res and res.headers:get("date"), "505 has a Date")
tap.is(res and res.headers:get("server"), "t/1", "505 has the Server name")
res = run({ date = false }, "GET / HTTP/2.0\r\nHost: h\r\n\r\n")
tap.ok(res and not res.headers:get("date"), "date = false leaves out Date")

-- A request that does not parse.
res = run({ error_reply = json }, "GET / HTTP/1.1\r\n\r\n")
tap.is(res and res.status, 400, "no host gives 400")
tap.is(res and res.headers:get("content-type"), "application/json", "the hook gives the fields")
tap.ok(res and res.body:find('^{"error":'), "the hook gives the body: " .. tostring(res and res.body))
tap.is(res and tonumber(res.headers:get("content-length")), res and #res.body, "the server sets the length")
tap.ok(res and res.headers:has_token("connection", "close"), "the connection closes")
tap.is(seen and seen.status, 400, "the hook sees the status")
tap.ok(seen and seen.code and seen.req == nil, "the hook sees the code, and no request")
tap.is(seen and seen.info and seen.info.peer.addr, "192.0.2.1", "the hook sees the peer")

res = run({ error_reply = json, limits = { max_fields = 2 } },
	"GET / HTTP/1.1\r\nHost: h\r\nA: 1\r\nB: 2\r\nC: 3\r\n\r\n")
tap.is(res and res.status, 431, "too many fields gives 431")
tap.is(res and res.headers:get("content-type"), "application/json", "431 through the hook")

res = run({ error_reply = json }, "GET / HTTP/1.1\r\nHo", "timeout")
tap.is(res and res.status, 408, "a slow head gives 408")
tap.is(seen and seen.code, "timeout", "408 through the hook")

-- The 500 after a handler error.
seen = nil
local errs
res, errs = run({ error_reply = json }, "GET /boom HTTP/1.1\r\nHost: h\r\n\r\n")
tap.is(res and res.status, 500, "a handler error gives 500")
tap.is(res and res.headers:get("content-type"), "application/json", "500 through the hook")
tap.is(seen and seen.req and seen.req.path, "/boom", "the hook sees the request")
tap.ok(seen and tostring(seen.error):find("boom"), "the hook sees the handler error")
tap.is(#errs, 1, "on_error still sees the handler error")

res = run({ error_reply = json }, "HEAD /boom HTTP/1.1\r\nHost: h\r\n\r\n")
tap.ok(res and res.status == 500 and res.body == "", "a 500 to HEAD has no body")

res = run({ error_reply = json }, "GET /none HTTP/1.1\r\nHost: h\r\n\r\n")
tap.is(res and res.status, 500, "no response gives 500")
tap.is(seen and seen.message, "no response", "no response through the hook")

-- A hook that fails, or gives nil, falls back to plain text.
res, errs = run({ error_reply = function()
	error("hook broke")
end }, "GET / HTTP/1.1\r\n\r\n")
tap.ok(res and res.status == 400 and res.headers:get("content-type"):find("^text/plain"),
	"a hook error falls back to plain text")
tap.ok(errs[1] and errs[1]:find("hook broke"), "on_error sees the hook error")

res, errs = run({ error_reply = function()
	error("hook broke")
end }, "GET /boom HTTP/1.1\r\nHost: h\r\n\r\n")
tap.ok(res and res.status == 500 and res.body == "internal server error\n",
	"a hook error on a 500 falls back to plain text")

res = run({ error_reply = function()
	return nil
end }, "GET / HTTP/1.1\r\n\r\n")
tap.ok(res and res.status == 400 and res.headers:get("content-type"):find("^text/plain"),
	"nil from the hook gives plain text")

for _, path in ipairs({ "/", "/boom" }) do
	local req = path == "/" and "GET / HTTP/1.1\r\n\r\n" or "GET /boom HTTP/1.1\r\nHost: h\r\n\r\n"
	res = run({ error_reply = function()
		return "x", { { "X-Bad", "a\1b" } }
	end }, req)
	tap.ok(res and res.headers:get("content-type") and res.headers:get("x-bad") == nil,
		"a bad field from the hook falls back to plain text: " .. path)
	res = run({ error_reply = function()
		return "abc", { { "Content-Length", "99" }, { "Transfer-Encoding", "chunked" } }
	end }, req)
	tap.ok(res and res.body == "abc" and res.headers:get("content-length") == "3",
		"the server owns the framing fields: " .. path)
end

tap.done()
