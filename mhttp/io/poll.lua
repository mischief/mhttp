-- SPDX-License-Identifier: ISC

--[[- A small scheduler over poll(2), for many connections in one process.

Each task is a coroutine. A stream wait parks the task, and the loop
waits for the fds of all parked tasks at once. It needs luaposix. With
`mhttp.sys` it uses kqueue or epoll, else poll(2).

	local loop = require("mhttp.io.poll").new()
	local l = assert(loop:listen("127.0.0.1", 8080))
	loop:serve(l, server)
	loop:run()

With kqueue or epoll, a pass costs time in proportion to the ready
fds. With poll(2), it costs time in proportion to all parked fds, which
is fine for some thousands of connections.

A kqueue does not go to a child after fork(2). The loop makes its
kqueue when a task first waits, so make the loop in the process that
runs it.

A wait outside a task of the loop blocks the process, as in
`mhttp.io.posix`.

@module mhttp.io.poll
]]

local posix = require("mhttp.io.posix")
local clock = require("mhttp.clock")
local ppoll = require("posix.poll")
local errno = require("posix.errno")

local M = {}

-- poll(fds, n, ms, ready) as in mhttp.sys: fds holds n pairs of fd and
-- want (1 read, 2 write). Puts the numbers of the ready entries in
-- ready and returns how many there are.
local sok, sys = pcall(require, "mhttp.sys")
local sys_poll = sok and sys.poll or function(fds, n, ms, ready)
	local set = {}
	for i = 1, n do
		local fd = fds[2 * i - 1]
		set[fd] = set[fd] or { events = {} }
		set[fd].events[fds[2 * i] == 1 and "IN" or "OUT"] = true
	end
	local r, err, en = ppoll.poll(set, ms)
	if not r then
		return nil, err, en
	end
	local k = 0
	for i = 1, n do
		local re = set[fds[2 * i - 1]].revents
		if re and (re.ERR or re.HUP or re.NVAL or re[fds[2 * i] == 1 and "IN" or "OUT"]) then
			k = k + 1
			ready[k] = i
		end
	end
	return k
end

-- Marks the yields of this module, so that other yields are an error.
local TAG = {}

local Loop = {}
Loop.__index = Loop

-- The values that a wait returns, shared so that a wake makes no table.
local GO = table.pack(true)
local CLOSED = table.pack(nil, "closed")
local TIMEOUT = table.pack(nil, "timeout")
local NONE = table.pack()

-- The fd waits of parked tasks, on a kqueue or epoll poller. Each
-- direction of an fd has one armed watch, keyed fd * 4 + want, and the
-- tasks that wait on it.
local Q = {}

function Q:watch(co, p)
	local w = p.mask == "r" and 1 or 2
	local key = p.fd * 4 + w
	p.key = key
	if self.waiters[key] == nil then
		self.waiters[key] = co
		if not self.kq then
			self.kq = assert(self.make_poller())
		end
		self.kq:arm(p.fd, w)
	else
		local l = self.extra[key] or {}
		self.extra[key] = l
		l[#l + 1] = co
	end
end

-- Ends the wait of a task that woke for another reason.
function Q:unwatch(co, p)
	local key = p.key
	p.key = nil
	local l = self.extra[key]
	if self.waiters[key] == co then
		if l and #l > 0 then
			self.waiters[key] = table.remove(l)
		else
			self.waiters[key] = nil
			self.kq:disarm(p.fd, p.mask == "r" and 1 or 2)
		end
	elseif l then
		for i, c in ipairs(l) do
			if c == co then
				table.remove(l, i)
				break
			end
		end
	end
	if l and #l == 0 then
		self.extra[key] = nil
	end
end

-- Moves the tasks of key to woken, from index k + 1. Returns the new k.
function Q:take(key, woken, k)
	local co = self.waiters[key]
	if not co then
		return k
	end
	self.waiters[key] = nil
	self.parked[co].key = nil
	k = k + 1
	woken[k] = co
	local l = self.extra[key]
	if l then
		for _, c in ipairs(l) do
			self.parked[c].key = nil
			k = k + 1
			woken[k] = c
		end
		self.extra[key] = nil
	end
	return k
end

function Q:gather(ms)
	if not self.kq then
		self.kq = assert(self.make_poller())
	end
	local out, woken = self.pready, self.pwoken
	local r, err, en = self.kq:wait(ms, out)
	if r == nil then
		return nil, err, en
	end
	local k = 0
	for i = 1, r do
		k = self:take(out[2 * i - 1] * 4 + out[2 * i], woken, k)
	end
	for i = 1, k do
		self:ready_task(woken[i], GO)
		woken[i] = nil
	end
	return true
end

function Q:closing(fd)
	local woken, k = {}, 0
	k = self:take(fd * 4 + 1, woken, k)
	k = self:take(fd * 4 + 2, woken, k)
	if self.kq then
		self.kq:forget(fd)
	end
	for i = 1, k do
		self:ready_task(woken[i], CLOSED)
	end
end

-- The fd waits of parked tasks, in a poll(2) set: entry i has fd
-- pfds[2i-1], want pfds[2i], and the task ptasks[i]. A parked task knows
-- its entry as p.slot.
local P = {}

function P:watch(co, p)
	local n = self.pn + 1
	self.pn = n
	self.pfds[2 * n - 1], self.pfds[2 * n] = p.fd, p.mask == "r" and 1 or 2
	self.ptasks[n] = co
	p.slot = n
end

-- Removes an entry. The last entry takes its place.
function P:unwatch(_, p)
	local i, n, fds, tasks = p.slot, self.pn, self.pfds, self.ptasks
	p.slot = nil
	if i ~= n then
		fds[2 * i - 1], fds[2 * i] = fds[2 * n - 1], fds[2 * n]
		tasks[i] = tasks[n]
		self.parked[tasks[i]].slot = i
	end
	fds[2 * n - 1], fds[2 * n], tasks[n] = nil, nil, nil
	self.pn = n - 1
end

function P:gather(ms)
	local ready, woken = self.pready, self.pwoken
	local r, err, en = sys_poll(self.pfds, self.pn, ms, ready)
	if r == nil then
		return nil, err, en
	end
	-- A wake moves entries in the set, so find the tasks first.
	for i = 1, r do
		woken[i] = self.ptasks[ready[i]]
	end
	for i = 1, r do
		self:ready_task(woken[i], GO)
		woken[i] = nil
	end
	return true
end

function P:closing(fd)
	for co, p in pairs(self.parked) do
		if p.fd == fd then
			self:ready_task(co, CLOSED)
		end
	end
end

--- Makes a loop.
-- @tparam[opt] table opts `on_error(err, task)` for a task that fails
-- (default: write the traceback to stderr); `max_run`, seconds a task
-- may run without a yield before it fails, so that one stuck task does
-- not stop the others (none); `poller`, false to use poll(2) even where
-- kqueue or epoll is present. MHTTP_POLLER=poll in the environment does
-- the same for every loop, for tests.
-- @treturn Loop
function M.new(opts)
	opts = opts or {}
	local make_poller = sok and sys.poller
	if opts.poller == false or os.getenv("MHTTP_POLLER") == "poll" then
		make_poller = nil
	end
	local loop = setmetatable({
		-- Tasks to resume, and the values for each. Spare is the
		-- other pair, which run swaps in.
		ready = {},
		rargs = {},
		spare = {},
		spare_args = {},
		parked = {},
		-- The parked record of each live task, used again at each park.
		recs = {},
		pfds = {},
		ptasks = {},
		pn = 0,
		waiters = {},
		extra = {},
		make_poller = make_poller,
		pready = {},
		pwoken = {},
		-- No deadline of a parked task is earlier.
		next_deadline = nil,
		count = 0,
		max_run = opts.max_run,
		on_error = opts.on_error or function(err)
			io.stderr:write("mhttp.io.poll: ", tostring(err), "\n")
		end,
	}, Loop)
	for k, f in pairs(make_poller and Q or P) do
		loop[k] = f
	end
	loop.backend = make_poller and "native" or "poll"
	loop.opts = {
		wait = function(s, mask, deadline)
			return loop:wait(s, mask, deadline)
		end,
		on_close = function(s)
			loop:closing(s.fd)
		end,
	}
	return loop
end

-- Makes a parked task ready. Its wait returns the values in args, a
-- table from table.pack.
function Loop:ready_task(co, args)
	local p = self.parked[co]
	if p and (p.slot or p.key) then
		self:unwatch(co, p)
	end
	self.parked[co] = nil
	local n = #self.ready + 1
	self.ready[n] = co
	self.rargs[n] = args
end

--- Makes a task in `suspend` ready. `suspend` returns the values.
-- @treturn boolean false when the task is not in `suspend`
function Loop:wake(co, ...)
	local p = self.parked[co]
	if not (p and p.suspended) then
		return false
	end
	self:ready_task(co, table.pack(...))
	return true
end

-- The count hook of max_run. It raises an error in a task that has run
-- too long since its resume.
local function watchdog(loop)
	return function()
		if loop.since and clock.now() - loop.since > loop.max_run then
			loop.since = nil
			error(("task ran %g seconds without a yield"):format(loop.max_run), 2)
		end
	end
end

--- Starts fn(...) in a new task. It runs on a later pass of the loop.
-- @treturn thread the task
function Loop:spawn(fn, ...)
	local co = coroutine.create(fn)
	self.count = self.count + 1
	if self.max_run then
		self.watchdog = self.watchdog or watchdog(self)
		debug.sethook(co, self.watchdog, "", 1000000)
	end
	local n = #self.ready + 1
	self.ready[n] = co
	self.rargs[n] = table.pack(...)
	return co
end

--- Parks the running task until another task calls `wake` on it.
-- @return the values given to `wake`
function Loop:suspend()
	assert(self.current, "suspend outside a task")
	return coroutine.yield(TAG, nil, nil, nil, true)
end

--- Tells whether the caller runs in a task of this loop.
function Loop:intask()
	return self.current ~= nil
end

--[[- Parks the running task until fd is ready or the deadline passes.
This is the wait hook of the streams that `stream`, `connect` and
`listen` make.
@param s a stream or a listener, with field fd
@tparam string mask "r" or "w"
@tparam[opt] number deadline from `mhttp.clock`
@return true, or nil and "timeout" or "closed"
]]
function Loop:wait(s, mask, deadline)
	if not self.current then
		return posix.poll_wait(s, mask, deadline)
	end
	return coroutine.yield(TAG, s.fd, mask, deadline)
end

--- Parks the running task for sec seconds.
function Loop:sleep(sec)
	local deadline = clock.after(sec)
	if not self.current then
		ppoll.poll({}, math.max(0, math.ceil(sec * 1000)))
		return
	end
	coroutine.yield(TAG, nil, nil, deadline)
end

-- Parks co after its resume returned ok, tag and the rest. The values
-- come as arguments, not in a table, to make no garbage.
local function park(self, co, ok, tag, fd, mask, deadline, suspended)
	self.since = nil
	self.current = nil
	if not ok then
		self.count = self.count - 1
		self.recs[co] = nil
		self.on_error(debug.traceback(co, tostring(tag)), co)
	elseif coroutine.status(co) == "dead" then
		self.count = self.count - 1
		self.recs[co] = nil
	elseif tag ~= TAG then
		self.count = self.count - 1
		self.recs[co] = nil
		self.on_error("a task yielded outside mhttp.io.poll; use mhttp.coro", co)
	else
		local p = self.recs[co]
		if not p then
			p = {}
			self.recs[co] = p
		end
		p.fd, p.mask, p.deadline, p.suspended = fd, mask, deadline, suspended
		self.parked[co] = p
		if fd then
			self:watch(co, p)
		end
		local nd = self.next_deadline
		if deadline and (not nd or deadline < nd) then
			self.next_deadline = deadline
		end
	end
end

-- Resumes one task with the values in args, and parks it again when it
-- yields.
function Loop:step(co, args)
	self.current = co
	if self.max_run then
		self.since = clock.now()
	end
	park(self, co, coroutine.resume(co, table.unpack(args, 1, args.n)))
end

-- Polls the parked tasks once, at most until the first deadline.
function Loop:poll()
	local deadline = self.next_deadline
	local ms = -1
	if #self.ready > 0 then
		ms = 0
	elseif deadline then
		ms = math.max(0, math.ceil((deadline - clock.now()) * 1000))
	end
	local ok, err, en = self:gather(ms)
	if not ok and en ~= errno.EINTR then
		error("poll: " .. tostring(err))
	end
	if not deadline or clock.now() < deadline then
		return
	end
	-- The first deadline passed: wake the tasks whose deadline passed,
	-- and find the next deadline.
	local now, expired, nd = clock.now(), {}, nil
	for co, p in pairs(self.parked) do
		local d = p.deadline
		if d and now >= d then
			expired[#expired + 1] = { co = co, p = p }
		elseif d and (not nd or d < nd) then
			nd = d
		end
	end
	self.next_deadline = nd
	-- A late poll can pass several deadlines. Keep their order.
	table.sort(expired, function(x, y)
		return x.p.deadline < y.p.deadline
	end)
	for _, e in ipairs(expired) do
		if e.p.fd then
			self:ready_task(e.co, TIMEOUT)
		else
			self:ready_task(e.co, NONE)
		end
	end
end

--- Runs the tasks until none is left or `stop` is called.
function Loop:run()
	self.stopping = false
	while self.count > 0 and not self.stopping do
		local ready, args = self.ready, self.rargs
		self.ready, self.rargs = self.spare or {}, self.spare_args or {}
		self.spare, self.spare_args = nil, nil
		for i = 1, #ready do
			self:step(ready[i], args[i])
			ready[i], args[i] = nil, nil
		end
		self.spare, self.spare_args = ready, args
		if self.count > 0 and not self.stopping then
			self:poll()
		end
	end
end

--- Makes `run` return after the current pass. Parked tasks stay parked.
function Loop:stop()
	self.stopping = true
end

local function merge(loop, opts)
	local o = { wait = loop.opts.wait, on_close = loop.opts.on_close }
	for k, v in pairs(opts or {}) do
		o[k] = v
	end
	return o
end

--- Same as `mhttp.io.posix.connect`, under the loop.
function Loop:connect(host, port, opts)
	return posix.connect(host, port, merge(self, opts))
end

--- Same as `mhttp.io.posix.listen`, under the loop.
function Loop:listen(host, port, opts)
	return posix.listen(host, port, merge(self, opts))
end

--- Wraps an fd the caller already has.
function Loop:stream(fd)
	return posix.stream(fd, self.opts)
end

--[[- Accepts connections in a task and serves each in its own task.

The accept task ends when the listener closes. Other accept errors go
to on_error, and the task tries again after 0.1 seconds.

@param listener from `listen`
@param server a `mhttp.server`
@tparam[opt] table opts `max`: connections at once; at the limit the
accept task waits for one to end. `gate`: a table `{max = n}` shared by
several serve calls, to limit their connections together.
@treturn thread the accept task
]]
function Loop:serve(listener, server, opts)
	local max = opts and opts.max or math.huge
	local gate = opts and opts.gate
	if gate then
		gate.n, gate.waiting = gate.n or 0, gate.waiting or {}
	end
	local active, acceptor, logged = 0, nil, -math.huge
	local function conn(s)
		local ok, err = xpcall(server.serve, debug.traceback, server, s)
		active = active - 1
		self:wake(acceptor)
		if gate then
			gate.n = gate.n - 1
			for t in pairs(gate.waiting) do
				gate.waiting[t] = nil
				self:wake(t)
			end
		end
		if not ok then
			error(err, 0)
		end
	end
	local function full()
		return active >= max or gate and gate.n >= gate.max
	end
	acceptor = self:spawn(function()
		while true do
			while full() do
				if gate then
					gate.waiting[acceptor] = true
				end
				self:suspend()
			end
			local s, err = listener:accept()
			-- Another listener can fill the gate while this one waits
			-- in accept. The new connection then waits for a place.
			while s and full() do
				if gate then
					gate.waiting[acceptor] = true
				end
				self:suspend()
			end
			if s then
				active = active + 1
				if gate then
					gate.n = gate.n + 1
				end
				self:spawn(conn, s)
			elseif not listener.fd then
				break
			else
				-- Such as EMFILE. Wait for other tasks to close fds, and
				-- log once in 10 seconds at most.
				if clock.now() - logged >= 10 then
					logged = clock.now()
					self.on_error("accept: " .. tostring(err))
				end
				self:sleep(0.1)
			end
		end
	end)
	return acceptor
end

return M
