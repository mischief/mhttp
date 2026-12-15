-- SPDX-License-Identifier: ISC
-- mhttpx worker CPU for many idle and a few busy tunnels over TLS, as
-- for a Tor bridge. The upstream sends pieces with a pause after each.
-- MHTTP_PROFILE=1 prints a profile of the worker.
-- With both set to 1, the busy clients also send pieces upstream.
-- usage: lua bench/tunnel.lua [idle] [busy] [seconds] [gap ms] [upstreams] [both]
package.path = "./?.lua;./?/init.lua;" .. package.path
if os.getenv("MHTTP_CPATH") then
	package.cpath = os.getenv("MHTTP_CPATH") .. "/?.so;" .. package.cpath
end

local PROFILE = os.getenv("MHTTP_PROFILE")
local prof = PROFILE and require("bench.prof")
local unistd = require("posix.unistd")
local signal = require("posix.signal")
-- The C calls get their own rows in the profile. Wrap them before the
-- modules that keep them in locals load.
if prof then
	local sys = require("mhttp.sys")
	sys.poll = prof.wrap(sys.poll, "C poll")
	unistd.read = prof.wrap(unistd.read, "C read")
	unistd.write = prof.wrap(unistd.write, "C write")
	require("mhttp.tls.libtls_core")
	local m = debug.getregistry()["mhttp.tls.ctx"].__index
	for _, k in ipairs({ "read", "write", "handshake" }) do
		m[k] = prof.wrap(m[k], "C tls_" .. k)
	end
end
local mpoll = require("mhttp.io.poll")
local server = require("mhttp.server")
local clock = require("mhttp.clock")
local daemon = require("mhttpx.daemon")

local IDLE = tonumber(arg[1]) or 100
local BUSY = tonumber(arg[2]) or 10
local SECS = tonumber(arg[3]) or 10
local GAP = (tonumber(arg[4]) or 5) / 1000
local UPS = tonumber(arg[5]) or 4
local BOTH = arg[6] == "1"
local SIZES = { 536, 553, 560, 560, 560, 3620, 4156, 7754 }

local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p " .. dir))
local certs = assert(unistd.getcwd()) .. "/test/certs/"

local function free_port()
	local l = assert(require("mhttp.io.posix").listen("127.0.0.1", 0))
	local p = l:port()
	l:close()
	return p
end

-- The upstream: answers 101, then sends pieces on /busy and only reads
-- on the other paths.
local up_port = free_port()
local up_loop = mpoll.new()
local up_l = assert(up_loop:listen("127.0.0.1", up_port))
local function upstream(loop, l)
	local pieces = {}
	for i, n in ipairs(SIZES) do
		pieces[i] = ("x"):rep(n)
	end
	loop:serve(l, server.new({ on_error = function() end, handler = function(req, res)
		res:start(101, { { "Upgrade", "websocket" }, { "Connection", "upgrade" } })
		local s = res:hijack()
		if req.path == "/busy" then
			loop:spawn(function()
				while s:read(65536, clock.after(3600)) do end
			end)
			local i = 0
			while true do
				i = i + 1
				if not s:write(pieces[i % #pieces + 1], clock.after(30)) then
					break
				end
				loop:sleep(GAP)
			end
		else
			while s:read(4096, clock.after(3600)) do end
		end
		s:close()
	end }))
	loop:run()
	unistd._exit(0)
end
-- The upstream processes share one listener, so that the upstream does
-- not limit the rate.
local up_pids = {}
for i = 1, UPS do
	up_pids[i] = assert(unistd.fork())
	if up_pids[i] == 0 then
		upstream(up_loop, up_l)
	end
end
unistd.close(up_l.fd)

local port = free_port()
local conf = dir .. "/mhttpx.lua"
local f = assert(io.open(conf, "w"))
f:write(([[
return {
	listen = { https = "127.0.0.1:%d" },
	tls = { cert = "%sserver.pem", key = "%sserver.key" },
	max_run = 10,
	access_log = "/dev/null",
	sites = { { host = "localhost", proxy = "http://127.0.0.1:%d" } },
}
]]):format(port, certs, certs, up_port))
f:close()
-- The profiler of the worker reads its commands from this pipe.
local ctl_r, ctl_w = unistd.pipe()
local rep_r, rep_w = unistd.pipe()
local fcntl = require("posix.fcntl")
fcntl.fcntl(ctl_r, fcntl.F_SETFL, fcntl.O_NONBLOCK)
local mx_pid = assert(unistd.fork())
if mx_pid == 0 then
	if prof then
		prof.start({ fd = ctl_r, out = rep_w })
	end
	daemon.warn = function() end
	daemon.run(conf)
	unistd._exit(0)
end

-- CPU seconds of the processes under the mhttpx master: from /proc on
-- Linux, else from ps, which gives hundredths of a second on OpenBSD.
local HZ = io.open("/proc/self/stat") and tonumber(io.popen("getconf CLK_TCK"):read("l"))
local function worker_cpu()
	local p = io.popen("pgrep -P " .. mx_pid)
	local total = 0
	for pid in p:lines() do
		if HZ then
			local fh = io.open("/proc/" .. pid .. "/stat")
			if fh then
				local fields = {}
				for w in fh:read("a"):gsub("^.*%) ", ""):gmatch("%S+") do
					fields[#fields + 1] = w
				end
				fh:close()
				total = total + (tonumber(fields[12]) + tonumber(fields[13])) / HZ
			end
		else
			local t = io.popen("ps -o time= -p " .. pid):read("l") or ""
			local m, sec = t:match("(%d+):([%d.]+)")
			total = total + (tonumber(m) or 0) * 60 + (tonumber(sec) or 0)
		end
	end
	p:close()
	return total
end

local loop = mpoll.new()
local got, ready = 0, 0
local pieces = {}
for i, n in ipairs(SIZES) do
	pieces[i] = ("y"):rep(n)
end
local function tunnel(path)
	loop:spawn(function()
		local s
		for _ = 1, 50 do
			s = loop:connect("127.0.0.1", port, { tls = { ca = certs .. "ca.pem", host = "localhost" } })
			if s then
				break
			end
			loop:sleep(0.1)
		end
		assert(s, "cannot connect to mhttpx")
		assert(s:write(("GET %s HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
			.. "Connection: upgrade\r\n\r\n"):format(path)))
		local buf = ""
		while not buf:find("\r\n\r\n", 1, true) do
			buf = buf .. assert(s:read(4096, clock.after(10)))
		end
		assert(buf:find("^HTTP/1.1 101"), buf)
		ready = ready + 1
		if BOTH and path == "/busy" then
			loop:spawn(function()
				local i = 0
				while true do
					i = i + 1
					if not s:write(pieces[i % #pieces + 1], clock.after(30)) then
						break
					end
					loop:sleep(GAP)
				end
			end)
		end
		while true do
			local d = s:read(65536, clock.after(3600))
			if not d then
				break
			end
			got = got + #d
		end
	end)
end
for _ = 1, IDLE do
	tunnel("/idle")
end
for _ = 1, BUSY do
	tunnel("/busy")
end
loop:spawn(function()
	while ready < IDLE + BUSY do
		loop:sleep(0.1)
	end
	loop:sleep(1)
	unistd.write(ctl_w, "s")
	local t0, b0, c0 = clock.now(), got, worker_cpu()
	loop:sleep(SECS)
	local dt, db, dc = clock.now() - t0, got - b0, worker_cpu() - c0
	unistd.write(ctl_w, "e")
	if prof then
		local r = loop:stream(rep_r)
		io.write(r:read(65536, clock.after(10)) or "no profile\n")
	end
	print(("idle %d busy %d gap %gms: %.2f MB/s, worker cpu %.1f%%, %.1f ms cpu per MB"):format(
		IDLE, BUSY, GAP * 1000, db / dt / 1e6, 100 * dc / dt, 1000 * dc / (db / 1e6)))
	signal.kill(mx_pid, signal.SIGTERM)
	for _, pid in ipairs(up_pids) do
		signal.kill(pid, signal.SIGKILL)
	end
	os.execute("rm -rf " .. dir)
	os.exit(0)
end)
loop:run()
