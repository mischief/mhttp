-- SPDX-License-Identifier: ISC
-- A server that ends a connection with input unread still delivers
-- its reply: it reads and drops the input before the fd closes.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local mpoll = require("mhttp.io.poll")
local server = require("mhttp.server")
local clock = require("mhttp.clock")

local BODY = 512 * 1024
local HEAD = "POST /up HTTP/1.1\r\nHost: x\r\nContent-Length: " .. BODY .. "\r\n\r\n"

-- Sends a request with a body over the server's limit, then reads the
-- reply. Gives the reply text and the read error.
local function upload(opts)
	local loop = mpoll.new({ on_error = function(e)
		tap.diag(tostring(e))
	end })
	opts.handler = function(_, res)
		res:send(200, "ok\n")
	end
	opts.on_error = function() end
	opts.limits = { max_body = 1024 }
	local l = assert(loop:listen("127.0.0.1", 0))
	loop:serve(l, server.new(opts))
	local got, gerr = {}, nil
	loop:spawn(function()
		local c = assert(loop:connect("127.0.0.1", l:port()))
		-- Part of the body comes with the head, so it is unread when
		-- the server replies and ends the connection.
		c:write(HEAD .. string.rep("x", 65536), clock.after(2))
		c:write(string.rep("x", BODY - 65536), clock.after(2))
		loop:sleep(0.1)
		while true do
			local s, err = c:read(65536, clock.after(5))
			if not s then
				gerr = err
				break
			end
			got[#got + 1] = s
		end
		c:close()
		l:close()
	end)
	loop:run()
	return table.concat(got), gerr
end

local reply, err = upload({})
tap.ok(reply:find("^HTTP/1.1 413"), "linger: the client reads the 413")
tap.is(err, "eof", "linger: the connection ends with a clean close")

-- linger = 0 closes at once, and the kernel resets the connection. A
-- client that sees the reset during an upload, as curl does, reports a
-- failed send and not the 413.
_, err = upload({ linger = 0 })
tap.ok(err ~= "eof" and err ~= "timeout", "no linger: the connection is reset")

tap.done()
