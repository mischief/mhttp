-- SPDX-License-Identifier: ISC
-- mhttpx worker CPU for many idle and a few busy tunnels over TLS, as
-- for a Tor bridge. The upstream sends pieces with a pause after each.
-- Linux only: it reads the worker CPU from /proc.
-- usage: lua bench/tunnel.lua [idle] [busy] [seconds] [gap ms]
package.path = "./?.lua;./?/init.lua;" .. package.path
if os.getenv("MHTTP_CPATH") then
	package.cpath = os.getenv("MHTTP_CPATH") .. "/?.so;" .. package.cpath
end

local unistd = require("posix.unistd")
local signal = require("posix.signal")
local mpoll = require("mhttp.io.poll")
local server = require("mhttp.server")
local clock = require("mhttp.clock")
local daemon = require("mhttpx.daemon")

local IDLE = tonumber(arg[1]) or 100
local BUSY = tonumber(arg[2]) or 10
local SECS = tonumber(arg[3]) or 10
local GAP = (tonumber(arg[4]) or 5) / 1000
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
local up_pid = assert(unistd.fork())
if up_pid == 0 then
	local loop = mpoll.new()
	local l = assert(loop:listen("127.0.0.1", up_port))
	local pieces = {}
	for i, n in ipairs(SIZES) do
		pieces[i] = ("x"):rep(n)
	end
	loop:serve(l, server.new({ on_error = function() end, handler = function(req, res)
		res:start(101, { { "Upgrade", "websocket" }, { "Connection", "upgrade" } })
		local s = res:hijack()
		if req.path == "/busy" then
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
local mx_pid = assert(unistd.fork())
if mx_pid == 0 then
	daemon.warn = function() end
	daemon.run(conf)
	unistd._exit(0)
end

-- User and system ticks of every process under the mhttpx master.
local function worker_ticks()
	local p = io.popen("pgrep -P " .. mx_pid)
	local total = 0
	for pid in p:lines() do
		local fh = io.open("/proc/" .. pid .. "/stat")
		if fh then
			local st = fh:read("a"):gsub("^.*%) ", "")
			fh:close()
			local fields = {}
			for w in st:gmatch("%S+") do
				fields[#fields + 1] = w
			end
			total = total + tonumber(fields[12]) + tonumber(fields[13])
		end
	end
	p:close()
	return total
end

local loop = mpoll.new()
local got, ready = 0, 0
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
	local hz = tonumber(io.popen("getconf CLK_TCK"):read("l"))
	local t0, b0, c0 = clock.now(), got, worker_ticks()
	loop:sleep(SECS)
	local dt, db, dc = clock.now() - t0, got - b0, (worker_ticks() - c0) / hz
	print(("idle %d busy %d gap %gms: %.2f MB/s, worker cpu %.1f%%, %.1f ms cpu per MB"):format(
		IDLE, BUSY, GAP * 1000, db / dt / 1e6, 100 * dc / dt, 1000 * dc / (db / 1e6)))
	signal.kill(mx_pid, signal.SIGTERM)
	signal.kill(up_pid, signal.SIGKILL)
	os.execute("rm -rf " .. dir)
	os.exit(0)
end)
loop:run()
