-- SPDX-License-Identifier: ISC
-- io.posix: listen and connect give the errno of a failed system call.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local posix = require("mhttp.io.posix")
local errno = require("posix.errno")
local socket = require("posix.sys.socket")

local l = assert(posix.listen("127.0.0.1", 0))
local port = l:port()

local s, err, en = posix.listen("127.0.0.1", port)
tap.ok(not s and err, "listen on a used port fails")
tap.is(en, errno.EADDRINUSE, "listen gives EADDRINUSE")

local fd = assert(socket.socket(socket.AF_INET, socket.SOCK_DGRAM, 0))
s, err, en = posix.listen(nil, nil, { fd = fd })
tap.ok(not s and err, "listen on a datagram fd fails")
tap.is(en, errno.EOPNOTSUPP, "listen on an fd gives EOPNOTSUPP")

s, err, en = posix.listen(nil, nil, { unix = "/nonexistent/mhttp.sock" })
tap.ok(not s and err, "listen on a unix path in no directory fails")
tap.is(en, errno.ENOENT, "listen gives ENOENT")

l:close()
s, err, en = posix.connect("127.0.0.1", port)
tap.ok(not s and err:find("^connect 127.0.0.1:"), "connect to a closed port fails")
tap.is(en, errno.ECONNREFUSED, "connect gives ECONNREFUSED")

s, err, en = posix.connect(nil, nil, { unix = "/nonexistent/mhttp.sock" })
tap.ok(not s and err, "connect to a missing unix socket fails")
tap.is(en, errno.ENOENT, "unix connect gives ENOENT")

local found, uv = pcall(require, "luv")
if found then
	local aio = require("mhttp.io.luv").new()
	l = assert(aio.listen("127.0.0.1", 0))
	s, err, en = aio.listen("127.0.0.1", l:port())
	tap.is(en, errno.EADDRINUSE, "luv listen gives EADDRINUSE")
	l:close()
	uv.run()
else
	tap.skip("luv", "luv not found")
end

tap.done()
