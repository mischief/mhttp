-- SPDX-License-Identifier: ISC

--[[- A reverse proxy handler.

It sends each request on to an upstream server with `mhttp.client`, and
streams both bodies, so a large upload or download is never held in
memory. It drops the hop-by-hop fields, adds X-Forwarded-For and
X-Forwarded-Proto, and keeps the Host field of the client. An Upgrade
request, such as a WebSocket, becomes a tunnel when the upstream answers
101; the tunnel needs `spawn` to copy both ways at once.

@module mhttp.proxy
]]

local client = require("mhttp.client")
local clock = require("mhttp.clock")
local sok, sys = pcall(require, "mhttp.sys")

local M = {}

-- All tunnels share one buffer. A task reads into it and writes it out
-- with no yield between. When the write must wait, the task moves the
-- rest to a buffer of its own. It keeps that buffer until a write does
-- not wait, so an idle tunnel holds no buffer.
local SCRATCH = 65536
local scratch = sok and sys.buffer(SCRATCH)

local function copy_buf(a, b, idle, count)
	local own
	while true do
		local n = a:read_into(scratch, clock.after(idle))
		if not n then
			return
		end
		local w = b:write_some(scratch, 1)
		if not w then
			return
		end
		if w == n then
			own = nil
		else
			own = own or sys.buffer(SCRATCH)
			own:set(scratch, w + 1)
			if not b:write_buf(own, 1, clock.after(idle)) then
				return
			end
		end
		count(n)
	end
end

local function copy_str(a, b, idle, count)
	while true do
		local s = a:read(65536, clock.after(idle))
		if not s then
			return
		end
		if not b:write(s, clock.after(idle)) then
			return
		end
		count(#s)
	end
end

-- Copies a to b until the end, then ends the write side of b. count(n)
-- gets the size of each piece.
local function copy(a, first, b, idle, count)
	if first and first ~= "" then
		if not b:write(first, clock.after(idle)) then
			return
		end
		count(#first)
	end
	if scratch and a.read_into and b.write_buf then
		copy_buf(a, b, idle, count)
	else
		copy_str(a, b, idle, count)
	end
	if b.shutdown then
		b:shutdown()
	end
end

-- The client address as text, for X-Forwarded-For.
local function peer_addr(req)
	local p = req.peer
	if type(p) == "table" then
		return p.addr
	end
	return p and tostring(p)
end

--[[- Makes a proxy handler.

@tparam table opts
 - `upstream`: a base URL such as "http://10.0.0.2:8080", or
   "unix:/path/to.sock" for http over a unix socket, or `fn(req)` that
   returns one, or nil and a status to answer with
 - `client`: an `mhttp.client`; default one with `connect`, `tls`,
   `idle` (60), `connect_timeout` (10), `pool_timeout` (30) and no
   whole-request timeout
 - `connect`: a connector for the default client, such as `loop.connect`
 - `tls`: TLS options for https upstreams
 - `proto`: the X-Forwarded-Proto value, such as "https"; or
   `fn(req)`. Default: nothing is added.
 - `forwarded_for` (true): append the client address to X-Forwarded-For
 - `request_headers(req, h)`, `response_headers(req, res, up)`: change
   the fields on the way through
 - `spawn(fn)`: starts fn in a new task; needed for Upgrade
 - `idle`: seconds without data before a tunnel closes (300)
 - `on_error(err, req)`: called when the upstream fails
 - `metrics`: an `mhttp.metrics` registry for upstream errors, open
   tunnels and tunnel bytes, with the label `upstream` from `name`, or
   the upstream URL when it is a string
@treturn function `handler(req, res)`
]]
function M.handler(opts)
	local name = opts.name or (type(opts.upstream) == "string" and opts.upstream or "dynamic")
	local errors, tunnels, tbytes
	if opts.metrics then
		errors = opts.metrics:counter("mhttp_proxy_upstream_errors_total",
			"upstream requests that failed", { "upstream", "kind" })
		tunnels = opts.metrics:gauge("mhttp_proxy_tunnels", "open tunnels", { "upstream" })
		tbytes = opts.metrics:counter("mhttp_proxy_tunnel_bytes_total",
			"bytes copied through tunnels", { "upstream", "direction" })
	end
	local up_l, down_l = { upstream = name, direction = "up" }, { upstream = name, direction = "down" }
	local function failed(err, req)
		if errors then
			errors:inc({ upstream = name, kind = type(err) == "table" and err.kind or "io" })
		end
		if opts.on_error then
			opts.on_error(err, req)
		end
	end
	local function counter(l)
		if not tbytes then
			return function() end
		end
		return tbytes:adder(l)
	end
	local cl = opts.client or client.new({
		connect = opts.connect,
		tls = opts.tls,
		timeout = math.huge,
		idle = opts.read_idle or 60,
		connect_timeout = opts.connect_timeout or 10,
		max_idle = opts.max_idle or 16,
		pool_timeout = opts.pool_timeout,
	})
	local tunnel_idle = opts.idle or 300

	return function(req, res)
		local base, status = opts.upstream, nil
		if type(base) == "function" then
			base, status = base(req)
		end
		if not base then
			return res:send(status or 502, "no upstream\n")
		end
		if req.method == "CONNECT" or req.form ~= "origin" then
			return res:send(400, "this is not a forward proxy\n")
		end

		local h = req.headers:clone()
		local upgrade = req.headers:has_token("connection", "upgrade") and req.headers:get("upgrade")
		h:strip_hop_by_hop()
		if upgrade then
			if not opts.spawn then
				return res:send(501, "upgrade is not supported here\n")
			end
			h:add("Connection", "upgrade")
			h:add("Upgrade", upgrade)
		end
		if opts.forwarded_for ~= false then
			local addr = peer_addr(req)
			if addr then
				local prev = req.headers:get_all("x-forwarded-for")
				h:del("x-forwarded-for")
				prev[#prev + 1] = addr
				h:add("X-Forwarded-For", table.concat(prev, ", "))
			end
		end
		local proto = opts.proto
		if type(proto) == "function" then
			proto = proto(req)
		end
		if proto then
			h:set("X-Forwarded-Proto", proto)
		end
		if opts.request_headers then
			opts.request_headers(req, h)
		end

		local body, length, body_err
		if not req.done then
			body = function()
				local s, err = req:read()
				if err then
					body_err = err
					error(err.message or tostring(err), 0)
				end
				return s
			end
			length = req.length
		end
		local unix
		if base:find("^unix:") then
			unix, base = base:sub(6), "http://localhost"
		end
		local up, err = cl:request({
			unix = unix,
			url = base:gsub("/+$", "") .. req.target,
			method = req.method,
			headers = h,
			body = body,
			length = length,
			stream = true,
		})
		if not up and body_err then
			-- The client sent a bad body; the upstream is not at fault.
			if res.started then
				return res:abort()
			end
			return res:send(body_err.status or 400, (body_err.message or "bad request body") .. "\n",
				{ { "Content-Type", "text/plain; charset=utf-8" } })
		end
		if not up then
			failed(err, req)
			if res.started then
				return res:abort()
			end
			local code = err.kind == "timeout" and 504 or 502
			return res:send(code, (code == 504 and "upstream timed out\n" or "bad gateway\n"),
				{ { "Content-Type", "text/plain; charset=utf-8" } })
		end

		local rh = up.headers:clone()
		local up_upgrade = up.status == 101 and rh:get("upgrade")
		rh:strip_hop_by_hop()
		if up.status == 101 then
			if not upgrade or not up_upgrade then
				up:close()
				return res:send(502, "unexpected 101 from upstream\n")
			end
			rh:add("Connection", "upgrade")
			rh:add("Upgrade", up_upgrade)
		end
		if opts.response_headers then
			opts.response_headers(req, res, up, rh)
		end
		res.headers = rh
		if up.status == 101 then
			local ok, serr = res:start(101)
			if not ok then
				up:close()
				return nil, serr
			end
			local down, down_rest = res:hijack()
			local upstream, up_rest = up:hijack()
			if not down or not upstream then
				if down then
					down:close()
				end
				if upstream then
					upstream:close()
				end
				return
			end
			local done = 0
			local tl = { upstream = name }
			if tunnels then
				tunnels:inc(tl)
			end
			local function finish()
				done = done + 1
				if done == 2 then
					down:close()
					upstream:close()
					if tunnels then
						tunnels:dec(tl)
					end
				end
			end
			opts.spawn(function()
				copy(upstream, up_rest, down, tunnel_idle, counter(down_l))
				finish()
			end)
			copy(down, down_rest, upstream, tunnel_idle, counter(up_l))
			finish()
			return
		end

		local ok, serr = res:start(up.status)
		if not ok then
			up:close()
			return nil, serr
		end
		while true do
			local s, rerr = up:read()
			if not s then
				if rerr then
					failed(rerr, req)
					return res:abort()
				end
				break
			end
			if not res:write(s) then
				up:close()
				return res:abort()
			end
		end
		return res:finish()
	end
end

return M
