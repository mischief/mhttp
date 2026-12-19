-- SPDX-License-Identifier: ISC

--[[- Streams under the luv loop.

The streams are those of `mhttp.io.posix`, so TLS, `read_into` and
`req:closed()` work as there. A wait starts a luv poll handle on the fd,
and a timer for the deadline, and yields the task. The callback makes
the task ready, and the adapter resumes it from the loop.

	local uv = require("luv")
	local io = require("mhttp.io.luv").new()
	local l = assert(io.listen("127.0.0.1", 8080))
	io.serve(l, server)
	uv.run()

A task is a coroutine from `spawn`, or one that the program made. A
coroutine of `mhttp.coro` inside it may wait too: the adapter resumes
the task, and the wait passes down. A wait outside a coroutine blocks
the process, as in `mhttp.io.posix`.

@module mhttp.io.luv
]]

local posix = require("mhttp.io.posix")
local clock = require("mhttp.clock")
local coro = require("mhttp.coro")
local socket = require("posix.sys.socket")

local M = {}

local FAMILY = { inet = socket.AF_INET, inet6 = socket.AF_INET6 }

--[[- Makes an adapter on the default luv loop.
@tparam[opt] table opts `uv`, the luv module (default require("luv"));
`on_error(err, task)` for a task that fails (default: write the
traceback to stderr)
@treturn table `opts`, `wait`, `spawn`, `suspend`, `wake`, `sleep`,
`resolve`, `connect`, `listen`, `stream` and `serve`
]]
function M.new(opts)
	opts = opts or {}
	local uv = opts.uv or require("luv")
	local on_error = opts.on_error or function(err)
		io.stderr:write("mhttp.io.luv: ", tostring(err), "\n")
	end
	local A = {}

	-- Tasks to resume, with the values for each. An idle handle runs
	-- them, so that no resume nests in a callback or in another task.
	local queue, qargs, idle = {}, {}, nil

	local function run_queue()
		local q, a = queue, qargs
		queue, qargs = {}, {}
		for i = 1, #q do
			local co = q[i]
			if coroutine.status(co) == "suspended" then
				local ok, err = coroutine.resume(co, table.unpack(a[i], 1, a[i].n))
				if not ok then
					on_error(debug.traceback(co, tostring(err)), co)
				end
			end
		end
		if #queue == 0 then
			idle:stop()
		end
	end

	local function ready(co, ...)
		queue[#queue + 1] = co
		qargs[#qargs + 1] = table.pack(...)
		if not idle then
			idle = uv.new_idle()
		end
		if #queue == 1 then
			idle:start(run_queue)
		end
	end

	-- The task to resume for the running coroutine, or nil outside one
	-- or when the main thread drives it.
	local function task()
		local co, main = coroutine.running()
		if main or not coroutine.isyieldable() then
			return nil
		end
		return coro.outer(co)
	end

	-- Yields until w.done. A resume for another reason yields again.
	local function park(w)
		repeat
			coroutine.yield()
		until w.done
	end

	--- Starts fn(...) in a new task. It runs on a later pass of the loop.
	-- @treturn thread the task
	function A.spawn(fn, ...)
		local co = coroutine.create(fn)
		ready(co, ...)
		return co
	end

	--- Parks the running task until `wake` is called on it.
	-- @return the values given to `wake`
	function A.suspend()
		local co = assert(task(), "suspend outside a task")
		local w = { co = co }
		A.suspended = A.suspended or setmetatable({}, { __mode = "k" })
		A.suspended[co] = w
		park(w)
		return table.unpack(w.args, 1, w.args.n)
	end

	--- Makes a task in `suspend` ready. `suspend` returns the values.
	-- @treturn boolean false when the task is not in `suspend`
	function A.wake(co, ...)
		local w = A.suspended and A.suspended[co]
		if not w then
			return false
		end
		A.suspended[co] = nil
		w.done, w.args = true, table.pack(...)
		ready(w.co)
		return true
	end

	--- Parks the running task for sec seconds.
	function A.sleep(sec)
		local co = task()
		if not co then
			uv.sleep(math.max(0, math.ceil(sec * 1000)))
			return
		end
		local w = { co = co }
		local t = uv.new_timer()
		t:start(math.max(0, math.ceil(sec * 1000)), 0, function()
			w.done = true
			ready(co)
		end)
		park(w)
		t:close()
	end

	-- The poll handle of an fd, its waiters by mask, and the timers
	-- that no wait uses now.
	local function handle(s)
		local h = s.luv
		if not h then
			h = { poll = uv.new_poll(s.fd), free = {} }
			s.luv = h
		end
		return h
	end

	local function update(h)
		local ev = (h.r and "r" or "") .. (h.w and "w" or "")
		if ev == "" then
			h.poll:stop()
			return
		end
		h.poll:start(ev, h.cb)
	end

	-- Ends the wait of w with ok and why, and makes its task ready.
	local function finish(w, ok, why)
		if w.t then
			w.t:stop()
		end
		w.done, w.ok, w.why = true, ok, why
		ready(w.co)
	end

	-- Ends every wait on mask.
	local function fire(h, mask, ok, why)
		local l = h[mask]
		if not l then
			return
		end
		h[mask] = nil
		for _, w in ipairs(l) do
			finish(w, ok, why)
		end
	end

	--[[- Parks the running task until fd is ready or the deadline passes.
	This is the wait hook of the streams that `stream`, `connect` and
	`listen` make. Readiness wakes every task that waits on the mask.
	@param s a stream or a listener, with field fd
	@tparam string mask "r" or "w"
	@tparam[opt] number deadline from `mhttp.clock`
	@return true, or nil and "timeout" or "closed"
	]]
	function A.wait(s, mask, deadline)
		local co = task()
		if not co then
			return posix.poll_wait(s, mask, deadline)
		end
		if not s.fd then
			return nil, "closed"
		end
		if deadline and deadline <= clock.now() then
			return nil, "timeout"
		end
		local h = handle(s)
		if not h.cb then
			h.cb = function(err, events)
				for _, m in ipairs({ "r", "w" }) do
					if h[m] and (err or (events or ""):find(m, 1, true)) then
						-- The read or write that follows gives the error.
						fire(h, m, true)
					end
				end
				update(h)
			end
		end
		local w = { co = co }
		local l = h[mask]
		if not l then
			l = {}
			h[mask] = l
		end
		l[#l + 1] = w
		update(h)
		if deadline then
			w.t = table.remove(h.free) or uv.new_timer()
			local ms = math.max(0, math.ceil((deadline - clock.now()) * 1000))
			w.t:start(ms, 0, function()
				local cur = h[mask]
				for i = 1, cur and #cur or 0 do
					if cur[i] == w then
						table.remove(cur, i)
						break
					end
				end
				if cur and #cur == 0 then
					h[mask] = nil
				end
				finish(w, nil, "timeout")
				update(h)
			end)
		end
		park(w)
		if w.t then
			-- After the stream closes, h is gone: close the timer.
			if s.luv == h then
				h.free[#h.free + 1] = w.t
			elseif not w.t:is_closing() then
				w.t:close()
			end
		end
		return w.ok, w.why
	end

	-- Ends the waits on s and frees its handles, before the fd closes.
	local function on_close(s)
		local h = s.luv
		if not h then
			return
		end
		s.luv = nil
		fire(h, "r", nil, "closed")
		fire(h, "w", nil, "closed")
		if not h.poll:is_closing() then
			h.poll:close()
		end
		for _, t in ipairs(h.free) do
			t:close()
		end
	end

	A.opts = { wait = A.wait, on_close = on_close }

	--[[- Looks up host with uv.getaddrinfo, without a block in a task.
	The resolve hook of `connect`.
	@return a list of addresses, or nil and the reason
	]]
	function A.resolve(host, port, deadline)
		local hints = { socktype = "stream" }
		local co = task()
		local res, err
		if not co then
			res, err = uv.getaddrinfo(host, tostring(port), hints)
		else
			local w = { co = co }
			local t
			local req = uv.getaddrinfo(host, tostring(port), hints, function(e, r)
				if not w.done then
					w.done, res, err = true, r, e
					ready(co)
				end
			end)
			if deadline then
				t = uv.new_timer()
				t:start(math.max(0, math.ceil((deadline - clock.now()) * 1000)), 0, function()
					if not w.done then
						w.done, err = true, "timeout"
						if req then
							uv.cancel(req)
						end
						ready(co)
					end
				end)
			end
			park(w)
			if t then
				t:close()
			end
		end
		if not res then
			return nil, err or "no address"
		end
		local out = {}
		for _, a in ipairs(res) do
			out[#out + 1] = { family = FAMILY[a.family], addr = a.addr, port = a.port or port }
		end
		if #out == 0 then
			return nil, "no address"
		end
		return out
	end

	local function merge(o)
		local m = { wait = A.wait, on_close = on_close, resolve = A.resolve }
		for k, v in pairs(o or {}) do
			m[k] = v
		end
		return m
	end

	--- Same as `mhttp.io.posix.connect`, with `resolve` from this module.
	function A.connect(host, port, o)
		return posix.connect(host, port, merge(o))
	end

	--- Same as `mhttp.io.posix.listen`. `fd` listens on a socket the
	-- caller has.
	function A.listen(host, port, o)
		return posix.listen(host, port, merge(o))
	end

	--- Wraps an fd the caller already has.
	function A.stream(fd)
		return posix.stream(fd, A.opts)
	end

	--[[- Accepts connections in a task and serves each in its own task.
	The accept task ends when the listener closes. Other accept errors go
	to on_error, and the task tries again after 0.1 seconds.
	@param listener from `listen`
	@param server a `mhttp.server`
	@tparam[opt] table o `max`: connections at once; at the limit the
	accept task waits for one to end
	@treturn thread the accept task
	]]
	function A.serve(listener, server, o)
		local max = o and o.max or math.huge
		local active, acceptor, logged = 0, nil, -math.huge
		local function conn(s)
			local ok, err = xpcall(server.serve, debug.traceback, server, s)
			active = active - 1
			A.wake(acceptor)
			if not ok then
				error(err, 0)
			end
		end
		acceptor = A.spawn(function()
			while true do
				while active >= max do
					A.suspend()
				end
				local s, err = listener:accept()
				if s then
					active = active + 1
					A.spawn(conn, s)
				elseif not listener.fd then
					break
				else
					if clock.now() - logged >= 10 then
						logged = clock.now()
						on_error("accept: " .. tostring(err))
					end
					A.sleep(0.1)
				end
			end
		end)
		return acceptor
	end

	return A
end

return M
