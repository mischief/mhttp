-- SPDX-License-Identifier: ISC
-- Buffers from mhttp.sys, and read_into, write_some and write_buf on
-- plain and TLS streams.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path
if os.getenv("MHTTP_CPATH") then
	package.cpath = os.getenv("MHTTP_CPATH") .. "/?.so;" .. package.cpath
end

local tap = require("tap")
local sys = require("mhttp.sys")
local mpoll = require("mhttp.io.poll")
local clock = require("mhttp.clock")
local unistd = require("posix.unistd")

-- sub and set follow string.sub.
do
	local b = sys.buffer(16)
	tap.is(#b, 0, "a new buffer is empty")
	tap.is(b:sub(), "", "sub of an empty buffer")
	local r, w = unistd.pipe()
	unistd.write(w, "hello world")
	tap.is(sys.read_into(r, b), 11, "read_into returns the count")
	tap.is(b:sub(), "hello world", "sub gives the data")
	tap.is(b:sub(7), "world", "sub from i")
	tap.is(b:sub(-5, -2), "worl", "sub with negative indexes")
	tap.is(b:sub(3, 2), "", "sub with i > j")
	tap.is(b:sub(1, 100), "hello world", "sub past the end")
	local c = sys.buffer(8)
	c:set(b, 7)
	tap.is(c:sub(), "world", "set copies from i")
	tap.ok(not pcall(c.set, c, b, 1), "set larger than the buffer fails")
	tap.ok(not pcall(sys.write_some, w, b, 13), "write_some past the end fails")
	require("mhttp.io.posix").nonblock(r)
	local n, err = sys.read_into(r, b)
	tap.ok(n == nil and err == "wouldblock", "read_into on an empty pipe would block")
	tap.is(#b, 0, "a failed read empties the buffer")
	unistd.close(r)
	unistd.close(w)
end

-- Copies all of a to b through a small buffer, with write_some and
-- write_buf as mhttp.proxy does. Returns the bytes copied.
local function pump(a, b, size)
	local buf, own, total = sys.buffer(size), sys.buffer(size), 0
	while true do
		local n = a:read_into(buf, clock.after(10))
		if not n then
			b:close()
			return total
		end
		local w = assert(b:write_some(buf, 1))
		if w < n then
			own:set(buf, w + 1)
			assert(b:write_buf(own, 1, clock.after(10)))
		end
		total = total + n
	end
end

-- A slow reader at the end, so that writes must wait.
local function slow_read(loop, s, want)
	local parts = {}
	while true do
		local d = s:read(65536, clock.after(10))
		if not d then
			break
		end
		parts[#parts + 1] = d
		if #parts % 16 == 0 then
			loop:sleep(0.001)
		end
	end
	return table.concat(parts) == want
end

local BIG = ("0123456789abcdef"):rep(1 << 18)

-- Plain streams.
do
	local loop = mpoll.new()
	local l = assert(loop:listen("127.0.0.1", 0))
	local ok, copied
	loop:spawn(function()
		local s = assert(l:accept())
		l:close()
		local r, w = unistd.pipe()
		local src = loop:stream(r)
		loop:spawn(function()
			assert(loop:stream(w):write(BIG))
			unistd.close(w)
		end)
		copied = pump(src, s, 8192)
		src:close()
	end)
	loop:spawn(function()
		local c = assert(loop:connect("127.0.0.1", l:port()))
		ok = slow_read(loop, c, BIG)
		c:close()
	end)
	loop:run()
	tap.is(copied, #BIG, "plain: pump copies every byte")
	tap.ok(ok, "plain: the slow reader gets the data")
end

-- TLS on both ends.
do
	local loop = mpoll.new()
	local certs = "test/certs/"
	local l = assert(loop:listen("127.0.0.1", 0, { tls = {
		cert = certs .. "server.pem", key = certs .. "server.key" } }))
	local ok, copied, echoed
	loop:spawn(function()
		local s = assert(l:accept())
		l:close()
		-- The server echoes through the buffers, TLS to TLS.
		copied = pump(s, s, 4096)
	end)
	loop:spawn(function()
		local c = assert(loop:connect("127.0.0.1", l:port(), { tls = {
			ca = certs .. "ca.pem", host = "localhost" } }))
		loop:spawn(function()
			assert(c:write(BIG, clock.after(10)))
			echoed = true
		end)
		local parts, got = {}, 0
		while got < #BIG do
			local d = c:read(65536, clock.after(10))
			if not d then
				break
			end
			parts[#parts + 1] = d
			got = got + #d
			if #parts % 16 == 0 then
				loop:sleep(0.001)
			end
		end
		ok = table.concat(parts) == BIG
		c:close()
	end)
	loop:run()
	tap.ok(echoed, "tls: the client sends all")
	tap.ok(ok, "tls: write_buf echoes every byte to a slow reader")
	tap.is(copied, #BIG, "tls: pump counts every byte")
end

tap.done()
