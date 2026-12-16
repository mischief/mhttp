-- SPDX-License-Identifier: ISC
-- Client bytes into the TLS server: mhttp.tls, the libtls glue in C and
-- the server behind them, over a socketpair. The handshake mostly
-- fails; the target looks for crashes and leaks in the error paths and
-- in the SNI and ALPN code. Input: the bytes the client sends.
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local posix = require("mhttp.io.posix")
local tls = require("mhttp.tls")
local server = require("mhttp.server")
local clock = require("mhttp.clock")

local dir = (os.getenv("MHTTP_SRC") or ".") .. "/test/certs/"
local opts = {
	certs = { { dir .. "server.pem", dir .. "server.key" } },
	alpn = { "http/1.1" },
}
assert(tls.prepare(opts, "server"))
local srv = server.new({
	handler = function(_, res)
		return res:send(200, "ok")
	end,
	on_error = function(err)
		error(err, 0)
	end,
	head = 0.05, idle = 0.05, body = 0.05,
})

return function(s)
	-- The socket buffer must hold it all: nothing reads the client side.
	s = s:sub(1, 65536)
	local a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	-- The client side writes everything, then says it is done.
	local n = 1
	while n <= #s do
		local w = unistd.write(b, s:sub(n, n + 65535))
		if not w then
			break
		end
		n = n + w
	end
	socket.shutdown(b, socket.SHUT_WR)
	local st = assert(tls.server(posix.stream(a), opts))
	st:handshake(clock.after(0.05))
	srv:serve(st)
	unistd.close(b)
end
