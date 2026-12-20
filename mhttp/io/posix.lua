-- SPDX-License-Identifier: ISC

--[[- Streams over sockets with luaposix.

A stream keeps its fd in non-blocking mode. When a call would block it
calls `wait(stream, mask, deadline)`. The default wait blocks in poll(2)
on that one fd. A scheduler passes its own wait, which parks the task;
see `mhttp.io.event`.

Name lookup uses a `resolve` hook when one is given, else getaddrinfo,
which blocks. A `tls` option wraps the streams with `mhttp.tls`.

@module mhttp.io.posix
]]

local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")
local stat = require("posix.sys.stat")
local fcntl = require("posix.fcntl")
local errno = require("posix.errno")
local ppoll = require("posix.poll")
local signal = require("posix.signal")
local clock = require("mhttp.clock")
local sok, sys = pcall(require, "mhttp.sys")
-- write(fd, s, i) writes from byte i of s.
local write = sok and sys.write or function(fd, s, i)
	return unistd.write(fd, i == 1 and s or s:sub(i))
end

local M = {}

local EAGAIN, EWOULDBLOCK, EINTR = errno.EAGAIN, errno.EWOULDBLOCK, errno.EINTR
local EINPROGRESS = errno.EINPROGRESS

-- luaposix has no SO_REUSEPORT constant. These are the system values.
M.SO_REUSEPORT = socket.SO_REUSEPORT or (function()
	local ok, uts = pcall(require, "posix.sys.utsname")
	local sys = ok and uts.uname().sysname or ""
	if sys == "Linux" then
		return 15
	elseif sys:find("BSD$") or sys == "Darwin" or sys == "DragonFly" then
		return 0x200
	end
end)()

local function wouldblock(en)
	return en == EAGAIN or en == EWOULDBLOCK
end

--- Ignores SIGPIPE for the process, so a write to a closed peer gives
-- an error instead of killing the process. `stream` calls it.
function M.ignore_sigpipe()
	if not M.sigpipe_ignored then
		signal.signal(signal.SIGPIPE, signal.SIG_IGN)
		M.sigpipe_ignored = true
	end
end

--- Sets O_NONBLOCK on fd.
function M.nonblock(fd)
	local flags = fcntl.fcntl(fd, fcntl.F_GETFL)
	return fcntl.fcntl(fd, fcntl.F_SETFL, flags | fcntl.O_NONBLOCK)
end

--- The default wait: poll(2) on one fd until it is ready or the
-- deadline passes.
-- @return true, or nil and "timeout" or an error message
function M.poll_wait(s, mask, deadline)
	local events = mask == "r" and { IN = true } or { OUT = true }
	while true do
		local ms = -1
		if deadline then
			ms = math.max(0, math.ceil((deadline - clock.now()) * 1000))
		end
		local n, err, en = ppoll.poll({ [s.fd] = { events = events } }, ms)
		if n == nil then
			if en ~= EINTR then
				return nil, err
			end
		elseif n > 0 then
			return true
		elseif deadline and clock.now() >= deadline then
			return nil, "timeout"
		end
	end
end

local Stream = {}
Stream.__index = Stream

--[[- Makes a stream that owns fd.
@tparam int fd a connected socket
@tparam[opt] table opts `wait(stream, mask, deadline)`, and `on_close(stream)`
called before the fd closes
@treturn Stream
]]
function M.stream(fd, opts)
	opts = opts or {}
	M.ignore_sigpipe()
	M.nonblock(fd)
	return setmetatable({
		fd = fd,
		wait = opts.wait or M.poll_wait,
		on_close = opts.on_close,
	}, Stream)
end

--- Reads up to max bytes.
-- @return a non-empty string, or nil and "eof", "timeout", "closed" or
-- an error message
function Stream:read(max, deadline)
	while true do
		if not self.fd then
			return nil, "closed"
		end
		local s, err, en = unistd.read(self.fd, max or 65536)
		if s then
			if s == "" then
				return nil, "eof"
			end
			return s
		elseif wouldblock(en) then
			local ok, werr = self:wait("r", deadline)
			if not ok then
				return nil, werr
			end
		elseif en ~= EINTR then
			return nil, err
		end
	end
end

--- Writes all of buf.
-- @return true, or nil and "timeout", "closed" or an error message
function Stream:write(buf, deadline)
	local off = 1
	while off <= #buf do
		if not self.fd then
			return nil, "closed"
		end
		local n, err, en = write(self.fd, buf, off)
		if n == 0 then
			-- A write that makes no progress would loop for ever.
			return nil, "eof"
		elseif n then
			off = off + n
		elseif wouldblock(en) then
			local ok, werr = self:wait("w", deadline)
			if not ok then
				return nil, werr
			end
		elseif en ~= EINTR then
			return nil, err
		end
	end
	return true
end

if sok then
	--- Reads into b, a buffer from `mhttp.sys.buffer`. The buffer keeps
	-- the data until the next read into it.
	-- @return the count, or nil and the reason, as `read`
	function Stream:read_into(b, deadline)
		while true do
			if not self.fd then
				return nil, "closed"
			end
			local n, err, en = sys.read_into(self.fd, b)
			if n then
				if n == 0 then
					return nil, "eof"
				end
				return n
			elseif wouldblock(en) then
				local ok, werr = self:wait("r", deadline)
				if not ok then
					return nil, werr
				end
			elseif en ~= EINTR then
				return nil, err
			end
		end
	end

	--- Writes once from byte i of b, and does not wait.
	-- @return the count, 0 when the fd is not ready, or nil and the error
	function Stream:write_some(b, i)
		if not self.fd then
			return nil, "closed"
		end
		local n, err, en = sys.write_some(self.fd, b, i)
		if n then
			return n
		elseif wouldblock(en) or en == EINTR then
			return 0
		end
		return nil, err
	end

	--- Writes all of b from byte i, and waits as `write` does.
	function Stream:write_buf(b, i, deadline)
		while i <= #b do
			local n, err = self:write_some(b, i)
			if not n then
				return nil, err
			elseif n > 0 then
				i = i + n
			else
				local ok, werr = self:wait("w", deadline)
				if not ok then
					return nil, werr
				end
			end
		end
		return true
	end
end

--- Ends the write side; the peer reads end of stream.
function Stream:shutdown()
	if self.fd then
		socket.shutdown(self.fd, socket.SHUT_WR)
	end
end

--- Closes the fd. A second close does nothing.
function Stream:close()
	if not self.fd then
		return
	end
	if self.on_close then
		self:on_close()
	end
	unistd.close(self.fd)
	self.fd = nil
end

--- Returns `{peer = {addr, port}, local = {addr, port}}`.
function Stream:info()
	if not self.fd then
		return {}
	end
	return {
		peer = socket.getpeername(self.fd),
		["local"] = socket.getsockname(self.fd),
	}
end

Stream.__close = Stream.close

-- Waits for a non-blocking connect to finish.
local function finish_connect(fd, s, deadline)
	local ok, err = s:wait("w", deadline)
	if not ok then
		return nil, err
	end
	local soerr = socket.getsockopt(fd, socket.SOL_SOCKET, socket.SO_ERROR)
	if soerr ~= 0 then
		return nil, (errno.errno(soerr)), soerr
	end
	return true
end

--- Tells the address family of a literal IP address, or nil for a name.
function M.literal(host)
	if host:find("^%d+%.%d+%.%d+%.%d+$") then
		return socket.AF_INET
	elseif host:find(":", 1, true) then
		return socket.AF_INET6
	end
end

-- Turns resolver results into getaddrinfo-shaped addresses.
local function addresses(list, port)
	local out = {}
	for _, a in ipairs(list) do
		if type(a) == "string" then
			local family = M.literal(a)
			if family then
				out[#out + 1] = { family = family, addr = a, port = port }
			end
		else
			out[#out + 1] = {
				family = a.family or M.literal(a.addr),
				addr = a.addr,
				port = a.port or port,
			}
		end
	end
	return out
end

--[[- Connects to host and port.

It tries each address in order until one connects.

@tparam string host a name or an address
@tparam int port
@tparam[opt] table opts `deadline`, `wait`, `on_close`, and
`resolve(host, port, deadline)`, which returns a list of address strings
or of `{family, addr, port}`, or nil and the reason. A literal address
skips the resolver. `tls`: options for `mhttp.tls.client`; host and sni
default to host. `unix`: the path of a unix socket to connect to in place
of host and port.
@treturn[1] Stream
@return[2] nil, the reason, and the errno of the last failed socket
call, if there was one
]]
function M.connect(host, port, opts)
	opts = opts or {}
	local addrs
	local family = not opts.unix and M.literal(host)
	if opts.unix then
		addrs = { { family = socket.AF_UNIX, path = opts.unix } }
	elseif family then
		addrs = { { family = family, addr = host, port = port } }
	elseif opts.resolve then
		local list, rerr = opts.resolve(host, port, opts.deadline)
		if not list then
			return nil, "lookup " .. host .. ": " .. tostring(rerr)
		end
		addrs = addresses(list, port)
	else
		local gerr
		addrs, gerr = socket.getaddrinfo(host, tostring(port),
			{ family = socket.AF_UNSPEC, socktype = socket.SOCK_STREAM })
		if not addrs then
			return nil, "lookup " .. host .. ": " .. tostring(gerr)
		end
	end
	local last, lasten = "no address", nil
	for _, a in ipairs(addrs) do
		local fd, serr, sen = socket.socket(a.family, socket.SOCK_STREAM, 0)
		if not fd then
			last, lasten = serr, sen
		else
			local s = M.stream(fd, opts)
			if a.family ~= socket.AF_UNIX then
				socket.setsockopt(fd, socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
			end
			local ok, cerr, en = socket.connect(fd, a)
			if not ok and en == EINPROGRESS then
				ok, cerr, en = finish_connect(fd, s, opts.deadline)
			end
			if ok and opts.tls then
				return M.start_tls(s, host, opts.tls, opts.deadline)
			elseif ok then
				return s
			end
			last, lasten = cerr, en
			s:close()
		end
	end
	if opts.unix then
		return nil, ("connect %s: %s"):format(opts.unix, tostring(last)), lasten
	end
	return nil, ("connect %s:%s: %s"):format(host, port, tostring(last)), lasten
end

--- Runs a TLS client handshake on s. On an error s is closed.
function M.start_tls(s, host, tls, deadline)
	local t = {}
	for k, v in pairs(tls) do
		t[k] = v
	end
	t.host = t.host or host
	if t.sni == nil and not M.literal(host) then
		t.sni = host
	end
	return require("mhttp.tls").client(s, t, deadline)
end

local Listener = {}
Listener.__index = Listener

--[[- Listens on host and port. Port 0 picks a free port.
@tparam string host such as "127.0.0.1" or "::"
@tparam int port
@tparam[opt] table opts `backlog`; `reuseport` to set SO_REUSEPORT, so
that several processes can each listen on the port and the kernel
spreads connections between them; `tls`, options for
`mhttp.tls.server`; and `wait` and `on_close` for the listener and for
the streams it accepts. `unix`: the path of a unix socket to listen on
in place of host and port, with `mode` (0660), `uid` and `gid` for the
socket file. A socket file that no process listens on is replaced.
`fd`: a bound socket the caller has, such as one from the service
manager, in place of host and port. The listener owns it, and an error
closes it.
@treturn[1] Listener
@return[2] nil, the reason, and the errno if a system call failed
]]
function M.listen(host, port, opts)
	opts = opts or {}
	if opts.fd then
		local ok, err, en = socket.listen(opts.fd, opts.backlog or socket.SOMAXCONN)
		if ok and opts.tls then
			ok, err = require("mhttp.tls").prepare(opts.tls, "server")
		end
		if not ok then
			unistd.close(opts.fd)
			return nil, err, en
		end
		M.nonblock(opts.fd)
		return setmetatable({
			fd = opts.fd,
			opts = opts,
			wait = opts.wait or M.poll_wait,
			on_close = opts.on_close,
		}, Listener)
	end
	local a
	if opts.unix then
		local ok, err, en = M.clear_unix(opts.unix)
		if not ok then
			return nil, err, en
		end
		a = { family = socket.AF_UNIX, path = opts.unix }
	else
		local addrs, gerr = socket.getaddrinfo(host, tostring(port), {
			family = socket.AF_UNSPEC, socktype = socket.SOCK_STREAM,
			flags = socket.AI_PASSIVE,
		})
		if not addrs then
			return nil, tostring(gerr)
		end
		a = addrs[1]
	end
	local fd, err, en = socket.socket(a.family, socket.SOCK_STREAM, 0)
	if not fd then
		return nil, err, en
	end
	socket.setsockopt(fd, socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
	if opts.reuseport then
		if not M.SO_REUSEPORT then
			unistd.close(fd)
			return nil, "SO_REUSEPORT is unknown on this system"
		end
		socket.setsockopt(fd, socket.SOL_SOCKET, M.SO_REUSEPORT, 1)
	end
	local ok
	ok, err, en = socket.bind(fd, a)
	if ok and opts.unix then
		ok, err, en = M.own_unix(opts.unix, opts)
	end
	if ok then
		ok, err, en = socket.listen(fd, opts.backlog or socket.SOMAXCONN)
	end
	if not ok then
		unistd.close(fd)
		return nil, err, en
	end
	if opts.tls then
		local tok, terr = require("mhttp.tls").prepare(opts.tls, "server")
		if not tok then
			unistd.close(fd)
			return nil, terr
		end
	end
	M.nonblock(fd)
	return setmetatable({
		fd = fd,
		opts = opts,
		wait = opts.wait or M.poll_wait,
		on_close = opts.on_close,
	}, Listener)
end

--- Accepts one connection.
-- @return a Stream and the peer address, or nil and the reason
function Listener:accept(deadline)
	while true do
		if not self.fd then
			return nil, "closed"
		end
		local fd, addr, en = socket.accept(self.fd)
		if fd then
			if not self.opts.unix then
				socket.setsockopt(fd, socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
			end
			local s = M.stream(fd, self.opts)
			if self.opts.tls then
				local terr
				s, terr = require("mhttp.tls").server(s, self.opts.tls)
				if not s then
					return nil, terr
				end
			end
			return s, addr
		elseif wouldblock(en) then
			local ok, err = self:wait("r", deadline)
			if not ok then
				return nil, err
			end
		elseif en ~= EINTR and en ~= errno.ECONNABORTED then
			return nil, addr
		end
	end
end

--- Returns the port the listener is bound to, or nil for a unix socket.
function Listener:port()
	return socket.getsockname(self.fd).port
end

-- Removes a socket file at path that no process listens on. Refuses
-- another kind of file, and a socket in use.
function M.clear_unix(path)
	local st = stat.lstat(path)
	if not st then
		return true
	end
	if stat.S_ISSOCK(st.st_mode) == 0 then
		return nil, path .. ": exists and is not a socket"
	end
	local fd = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM, 0)
	if fd then
		local ok = socket.connect(fd, { family = socket.AF_UNIX, path = path })
		unistd.close(fd)
		if ok then
			return nil, path .. ": a process listens on it"
		end
	end
	local ok, err, en = os.remove(path)
	if not ok then
		return nil, err, en
	end
	return true
end

-- Sets the mode and owner of a new socket file.
function M.own_unix(path, opts)
	local ok, err, en = stat.chmod(path, opts.mode or tonumber("660", 8))
	if not ok then
		return nil, err, en
	end
	if opts.uid or opts.gid then
		ok, err, en = unistd.chown(path, opts.uid or -1, opts.gid or -1)
		if not ok then
			return nil, err, en
		end
	end
	return true
end

function Listener:close()
	if self.fd then
		if self.on_close then
			self:on_close()
		end
		unistd.close(self.fd)
		self.fd = nil
	end
end

return M
