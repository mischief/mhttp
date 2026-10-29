-- SPDX-License-Identifier: ISC
-- A sampling profiler. A count hook in every thread charges the CPU
-- time since the last sample to the current line and to each function
-- on the stack; time in C goes to the calling line. "s" on the control
-- fd starts sampling, "e" ends it and writes the report to the out fd.
-- Only a child of the starting process reads the fd, as a worker is.

local unistd = require("posix.unistd")

local M = {}

local SELF = debug.getinfo(1, "S").source

local self_t, incl_t, total = {}, {}, 0
local last, active, done = os.clock(), false, false
local opts

-- Charges dt to the stack of th, or of the running thread when th is nil.
local function charge(th, base, dt)
	local get = th and function(l, w)
		return debug.getinfo(th, l, w)
	end or function(l, w)
		return debug.getinfo(l + 1, w)
	end
	local top = get(base, "Sl")
	if not top or top.source == SELF then
		return
	end
	local key = top.short_src .. ":" .. (top.currentline or 0)
	self_t[key] = (self_t[key] or 0) + dt
	local seen = {}
	for l = base, base + 40 do
		local fi = get(l, "S")
		if not fi then
			break
		end
		local fk = fi.short_src .. ":" .. fi.linedefined
		if not seen[fk] then
			seen[fk] = true
			incl_t[fk] = (incl_t[fk] or 0) + dt
		end
	end
	total = total + dt
end

local function report()
	local out = {}
	local f = { write = function(_, x)
		out[#out + 1] = x
	end }
	local function top(t, title)
		local keys = {}
		for k in pairs(t) do
			keys[#keys + 1] = k
		end
		table.sort(keys, function(a, b)
			return t[a] > t[b]
		end)
		f:write(("== %s (%.3f s sampled)\n"):format(title, total))
		for i = 1, math.min(#keys, opts.top or 40) do
			f:write(("%6.2f%%  %s\n"):format(100 * t[keys[i]] / total, keys[i]))
		end
	end
	top(self_t, "self, by line")
	top(incl_t, "inclusive, by function")
	unistd.write(opts.out, table.concat(out))
end

local checks, owner = 0, nil
local read = unistd.read
local function tick()
	checks = checks + 1
	if checks % 2000 ~= 0 or done or unistd.getpid() == owner then
		return
	end
	local c = read(opts.fd, 1)
	if c == "s" then
		active, total, self_t, incl_t = true, 0, {}, {}
	elseif c == "e" and active then
		active, done = false, true
		report()
	end
end

-- The time in the profiler itself is left out: last is set at the end.
local function hook()
	local dt = os.clock() - last
	tick()
	if active then
		charge(nil, 3, dt)
	end
	last = os.clock()
end

--- Wraps a C function so that its CPU time goes to label.
function M.wrap(fn, label)
	return function(...)
		local t0 = os.clock()
		if active then
			charge(nil, 3, t0 - last)
		end
		local r = table.pack(fn(...))
		local t1 = os.clock()
		if active then
			self_t[label] = (self_t[label] or 0) + t1 - t0
			incl_t[label] = (incl_t[label] or 0) + t1 - t0
			total = total + t1 - t0
		end
		last = t1
		return table.unpack(r, 1, r.n)
	end
end

--[[- Starts sampling every `every` instructions.
@tparam table o `fd`, the non-blocking control fd; `out`, the fd for
the report; `every` (200); `top` (40), lines in each list
]]
function M.start(o)
	opts, owner = o, unistd.getpid()
	local every = o.every or 200
	debug.sethook(hook, "", every)
	local resume = coroutine.resume
	coroutine.resume = function(co, ...)
		if active then
			charge(nil, 3, os.clock() - last)
		end
		debug.sethook(co, hook, "", every)
		last = os.clock()
		local r = table.pack(resume(co, ...))
		if active and coroutine.status(co) == "suspended" then
			charge(co, 1, os.clock() - last)
		end
		last = os.clock()
		return table.unpack(r, 1, r.n)
	end
end

return M
