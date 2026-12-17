-- SPDX-License-Identifier: ISC
-- req:closed(): a handler learns that the client left.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local mpoll = require("mhttp.io.poll")
local posix = require("mhttp.io.posix")
local server = require("mhttp.server")
local clock = require("mhttp.clock")
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")

local REQ = "GET /s HTTP/1.1\r\nHost: x\r\n\r\n"

-- A handler that sends a first piece, then asks req:closed() each 10 ms
-- for up to wait seconds. got gets the answer, the time it took and
-- the longest call.
local function streamer(got, wait)
	return function(req, res)
		res:start(200)
		res:write("tick\n")
		local t0, slow, closed, after = clock.now(), 0, false, nil
		while clock.now() - t0 < wait do
			local t = clock.now()
			closed = req:closed()
			slow = math.max(slow, clock.now() - t)
			if closed then
				after = clock.now() - t0
				break
			end
			got.loop:sleep(0.01)
		end
		-- Only the first request of a connection counts.
		if got.closed == nil then
			got.closed, got.after, got.slow = closed, after, slow
		end
		res:finish()
	end
end

-- Runs a client task against a streamer under a poll loop.
local function run(name, wait, opts, client)
	local got = { loop = mpoll.new({ on_error = function(e)
		tap.diag(name .. ": " .. tostring(e))
	end }) }
	local loop = got.loop
	local l = assert(loop:listen("127.0.0.1", 0, opts))
	loop:serve(l, server.new({ handler = streamer(got, wait), on_error = function() end }))
	loop:spawn(function()
		local ok, err = pcall(client, loop, l:port(), got)
		if not ok then
			tap.diag(name .. ": " .. tostring(err))
		end
		loop:sleep(wait + 0.1)
		l:close()
	end)
	loop:run()
	return got
end

-- Reads until the first piece of the reply.
local function first(s)
	local buf = ""
	while not buf:find("tick", 1, true) do
		local d = s:read(4096, clock.after(2))
		if not d then
			break
		end
		buf = buf .. d
	end
	return buf
end

local got = run("close", 2, nil, function(loop, port)
	local s = assert(loop:connect("127.0.0.1", port))
	assert(s:write(REQ))
	first(s)
	s:close()
end)
tap.ok(got.closed and got.after < 0.5, "a close is seen: " .. tostring(got.after))

got = run("reset", 2, nil, function(loop, port)
	local s = assert(loop:connect("127.0.0.1", port))
	assert(s:write(REQ))
	first(s)
	assert(socket.setsockopt(s.fd, socket.SOL_SOCKET, socket.SO_LINGER, 1, 0))
	s:close()
end)
tap.ok(got.closed and got.after < 0.5, "a reset is seen: " .. tostring(got.after))

got = run("half close", 2, nil, function(loop, port)
	local s = assert(loop:connect("127.0.0.1", port))
	assert(s:write(REQ))
	first(s)
	socket.shutdown(s.fd, socket.SHUT_WR)
	loop:sleep(1)
	s:close()
end)
tap.ok(got.closed, "a half close counts as closed")

got = run("open", 0.2, nil, function(loop, port)
	local s = assert(loop:connect("127.0.0.1", port))
	assert(s:write(REQ))
	first(s)
	loop:sleep(0.5)
	s:close()
end)
tap.is(got.closed, false, "an open connection is not closed")
tap.ok(got.slow < 0.05, "closed() does not wait: " .. tostring(got.slow))

-- Bytes of the next request that closed() reads stay for that request.
local replies
got = run("pipelined", 0.1, nil, function(loop, port)
	local s = assert(loop:connect("127.0.0.1", port))
	assert(s:write(REQ))
	first(s)
	assert(s:write(REQ))
	local buf, t = "", clock.after(2)
	-- first() took the first reply up to its piece; one more comes.
	while not buf:find("tick", 1, true) do
		local d = s:read(4096, t)
		if not d then
			break
		end
		buf = buf .. d
	end
	replies = select(2, buf:gsub("HTTP/1.1 200", ""))
	s:close()
end)
tap.is(got.closed, false, "a pipelined request is not a close")
tap.is(replies, 1, "the pipelined request is served")

-- TLS: the close_notify and the FIN come through libtls.
local tls_ok = pcall(require, "mhttp.tls.libtls")
if tls_ok then
	local o = { tls = { cert = "test/certs/server.pem", key = "test/certs/server.key" } }
	got = run("tls", 2, o, function(loop, port)
		local s = assert(loop:connect("127.0.0.1", port, { tls = { verify = false } }))
		assert(s:write(REQ))
		first(s)
		s:close()
	end)
	tap.ok(got.closed and got.after < 0.5, "a TLS close is seen: " .. tostring(got.after))
else
	tap.skip("tls", "no TLS backend")
end

-- A blocking stream: closed() reads without a wait.
do
	local a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	assert(unistd.write(b, REQ))
	local r = {}
	local srv = server.new({ on_error = function() end, handler = function(req, res)
		local t = clock.now()
		r.open = req:closed()
		r.slow = clock.now() - t
		unistd.close(b)
		r.gone = req:closed()
		return res:send(200, "x")
	end })
	srv:serve(posix.stream(a))
	tap.is(r.open, false, "blocking: open")
	tap.ok(r.slow < 0.05, "blocking: no wait")
	tap.is(r.gone, true, "blocking: closed")
end

-- A stream with its own closed method answers for itself.
do
	local left = false
	local s = { input = REQ }
	function s:read()
		local d = self.input
		self.input = nil
		if d then
			return d
		end
		return nil, "timeout"
	end
	function s:write()
		return true
	end
	function s:close() end
	function s:closed()
		return left
	end
	local r = {}
	server.new({ on_error = function() end, handler = function(req, res)
		r[1] = req:closed()
		left = true
		r[2] = req:closed()
		return res:send(200, "x")
	end }):serve(s)
	tap.ok(r[1] == false and r[2] == true, "the stream method answers")
end

tap.done()
