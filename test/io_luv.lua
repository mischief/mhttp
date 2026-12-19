-- SPDX-License-Identifier: ISC
-- End to end in one process under luv. Every connection and every
-- client is a task. Skips when luv is not found.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local found, uv = pcall(require, "luv")
if not found then
	tap.skip("luv", "luv not found")
	tap.done()
	return
end

local server = require("mhttp.server")
local client = require("mhttp.client")
local clock = require("mhttp.clock")
local coro = require("mhttp.coro")
local socket = require("posix.sys.socket")
local unistd = require("posix.unistd")

local errors = {}
local aio = require("mhttp.io.luv").new({ on_error = function(err)
	errors[#errors + 1] = err
end })

-- Runs fn as a task and the loop until every handle is gone.
local function run(name, fn)
	aio.spawn(function()
		local ok, err = xpcall(fn, debug.traceback)
		if not ok then
			tap.ok(false, name)
			tap.diag(err)
		end
	end)
	uv.run()
end

local srv = server.new({ handler = require("app"), on_error = function() end, max_body = 1 << 20 })

run("e2e", function()
	local l = assert(aio.listen("127.0.0.1", 0))
	aio.serve(l, srv)
	require("e2e")(tap, l:port(), aio.connect)

	-- Many clients at once, each on its own connection.
	local N, M, done, bad = 20, 10, 0, 0
	local me = coroutine.running()
	for _ = 1, N do
		aio.spawn(function()
			local c = client.new({ connect = aio.connect, timeout = 10 })
			for _ = 1, M do
				local res = c:get(("http://127.0.0.1:%d/hello"):format(l:port()))
				if not (res and res.body == "hello") then
					bad = bad + 1
				end
			end
			c:close()
			done = done + 1
			if done == N then
				aio.wake(me)
			end
		end)
	end
	aio.suspend()
	tap.is(bad, 0, ("%d clients, %d requests each"):format(N, M))

	-- The resolver: a name goes through uv.getaddrinfo.
	local c = client.new({ connect = aio.connect, timeout = 10 })
	local res, err = c:get(("http://localhost:%d/hello"):format(l:port()))
	tap.ok(res and res.body == "hello", "a name resolves: " .. tostring(err and err.message))
	c:close()
	local addrs, rerr = aio.resolve("nonexistent.invalid", 80)
	tap.ok(not addrs and rerr, "a bad name fails: " .. tostring(rerr))
	l:close()
end)

run("waits", function()
	-- A timeout, then data.
	local a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	local sa = aio.stream(a)
	local t = clock.now()
	local d, err = sa:read(10, clock.after(0.05))
	tap.ok(not d and err == "timeout" and clock.now() - t >= 0.04, "read times out")
	tap.is(select(2, sa:read(10, clock.now())), "timeout", "a past deadline does not wait")
	aio.spawn(function()
		aio.sleep(0.02)
		unistd.write(b, "hi")
	end)
	tap.is(sa:read(10, clock.after(2)), "hi", "read wakes on data")

	-- A close wakes the waiter.
	local got
	aio.spawn(function()
		got = select(2, sa:read(10, clock.after(2)))
	end)
	aio.sleep(0.02)
	sa:close()
	aio.sleep(0.02)
	tap.is(got, "closed", "close wakes a waiter")
	unistd.close(b)

	-- A read and a write wait on one stream at the same time.
	a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	sa = aio.stream(a)
	local sb = aio.stream(b)
	local r, w
	aio.spawn(function()
		r = sa:read(10, clock.after(5))
	end)
	aio.spawn(function()
		w = sa:write(("x"):rep(4 << 20), clock.after(5))
	end)
	aio.sleep(0.05)
	sb:write("ping")
	local n = 0
	while n < 4 << 20 do
		local s = sb:read(1 << 16, clock.after(5))
		if not s then
			break
		end
		n = n + #s
	end
	aio.sleep(0.01)
	tap.is(r, "ping", "the reader gets its data while a writer waits")
	tap.ok(w == true and n == 4 << 20, "the writer finishes")
	sa:close()
	sb:close()

	-- A wait inside an mhttp.coro coroutine resumes through the task.
	a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	sa = aio.stream(a)
	local inner = coro.wrap(function()
		return sa:read(10, clock.after(2))
	end)
	aio.spawn(function()
		aio.sleep(0.02)
		unistd.write(b, "deep")
	end)
	tap.is(inner(), "deep", "a nested coroutine waits")
	sa:close()
	unistd.close(b)

	-- Sleeps end in order.
	local order = {}
	local me = coroutine.running()
	for _, s in ipairs({ 0.03, 0.01, 0.02 }) do
		aio.spawn(function()
			aio.sleep(s)
			order[#order + 1] = s
			if #order == 3 then
				aio.wake(me)
			end
		end)
	end
	aio.suspend()
	tap.is(table.concat(order, " "), "0.01 0.02 0.03", "sleeps wake in order")
end)

-- Outside a task, a wait blocks as in mhttp.io.posix.
do
	local a, b = assert(socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0))
	local sa = aio.stream(a)
	tap.is(select(2, sa:read(10, clock.after(0.02))), "timeout", "a wait outside a task blocks")
	sa:close()
	unistd.close(b)
end

-- req:closed() sees a client leave.
run("closed", function()
	local seen
	local s2 = server.new({ on_error = function() end, handler = function(req, res)
		res:start(200)
		res:write("tick\n")
		local t = clock.now()
		while clock.now() - t < 2 do
			if req:closed() then
				seen = clock.now() - t
				break
			end
			aio.sleep(0.01)
		end
		res:finish()
	end })
	local l = assert(aio.listen("127.0.0.1", 0))
	aio.serve(l, s2)
	local s = assert(aio.connect("127.0.0.1", l:port()))
	s:write("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
	local buf = ""
	while not buf:find("tick") do
		buf = buf .. (s:read(4096, clock.after(2)) or "")
	end
	s:close()
	aio.sleep(0.2)
	tap.ok(seen and seen < 0.5, "req:closed() sees the close: " .. tostring(seen))
	l:close()
end)

-- TLS on both sides.
if pcall(require, "mhttp.tls.libtls") then
	run("tls", function()
		local o = { tls = { cert = "test/certs/server.pem", key = "test/certs/server.key" } }
		local l = assert(aio.listen("127.0.0.1", 0, o))
		aio.serve(l, srv)
		local c = client.new({ connect = aio.connect, timeout = 10, tls = { ca = "test/certs/ca.pem" } })
		local res, err = c:get(("https://localhost:%d/big"):format(l:port()))
		tap.ok(res and #res.body == 16 * 65536, "TLS: a large reply: " .. tostring(err and err.message))
		c:close()
		l:close()
	end)
else
	tap.skip("tls", "no TLS backend")
end

-- A listener on an fd the caller has, and max.
run("fd", function()
	local fd = assert(socket.socket(socket.AF_INET, socket.SOCK_STREAM, 0))
	assert(socket.bind(fd, { family = socket.AF_INET, addr = "127.0.0.1", port = 0 }))
	local l = assert(aio.listen(nil, nil, { fd = fd }))
	local port = l:port()
	aio.serve(l, srv, { max = 1 })
	local a = assert(aio.connect("127.0.0.1", port))
	a:write("GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
	tap.ok((a:read(4096, clock.after(2)) or ""):find("^HTTP/1.1 200"), "fd: served")
	local b = assert(aio.connect("127.0.0.1", port))
	b:write("GET /hello HTTP/1.1\r\nHost: x\r\n\r\n")
	tap.is(select(2, b:read(4096, clock.after(0.2))), "timeout", "max: the second connection waits")
	a:close()
	tap.ok((b:read(4096, clock.after(2)) or ""):find("^HTTP/1.1 200"), "max: served after the first ends")
	b:close()
	l:close()
end)

-- Several tasks wait on one fd: a timeout ends only its own wait, and
-- readiness wakes the rest.
run("waiters", function()
	local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
	local s = aio.stream(a)
	local got = {}
	local function waiter(name, deadline)
		aio.spawn(function()
			got[name] = table.pack(aio.wait(s, "r", deadline))
		end)
	end
	waiter("one")
	waiter("two")
	waiter("short", clock.after(0.02))
	aio.sleep(0.1)
	tap.is(got.short and got.short[2], "timeout", "waiters: the short wait times out")
	tap.ok(got.one == nil and got.two == nil, "waiters: the others still wait")
	unistd.write(b, "x")
	aio.sleep(0.05)
	tap.ok(got.one and got.one[1], "waiters: data wakes the first")
	tap.ok(got.two and got.two[1], "waiters: data wakes the second")
	unistd.read(a, 1)
	waiter("closed")
	aio.sleep(0.01)
	s:close()
	aio.sleep(0.01)
	tap.is(got.closed and got.closed[2], "closed", "waiters: close ends a wait")
	unistd.close(b)
end)

-- An mhttp.coro chain that the main thread drives has no task: its
-- waits block, as outside a coroutine.
do
	local co = coro.create(function()
		aio.sleep(0.01)
		local a, b = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM, 0)
		local s = aio.stream(a)
		local _, err = s:read(16, clock.after(0.01))
		s:close()
		unistd.close(b)
		return err
	end)
	local ok, err = coro.resume(co)
	tap.ok(ok, "main-driven coro: the waits block")
	tap.is(err, "timeout", "main-driven coro: a read times out")
end

-- A listen on a given fd that fails closes the fd.
do
	local fd = assert(socket.socket(socket.AF_INET, socket.SOCK_DGRAM, 0))
	tap.ok(not aio.listen(nil, nil, { fd = fd }), "fd: listen on a datagram socket fails")
	tap.ok(not unistd.close(fd), "fd: the failed listen closed it")
end

tap.is(#errors, 0, "no task errors")
for _, e in ipairs(errors) do
	tap.diag(e)
end
tap.done()
