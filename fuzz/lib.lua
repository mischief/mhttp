-- SPDX-License-Identifier: ISC
-- Helpers for the fuzz targets: streams in memory and output checks.
local parse = require("mhttp.parse")

local M = {}

-- Splits s into pieces of 1 to step bytes, the sizes taken from seed.
function M.pieces(s, seed)
	local out, i, x = {}, 1, seed * 2654435761 % 4294967296
	while i <= #s do
		x = (x * 1103515245 + 12345) % 2147483648
		local n = x % (seed % 64 + 1) + 1
		out[#out + 1] = s:sub(i, i + n - 1)
		i = i + n
	end
	return out
end

local Stream = {}
Stream.__index = Stream

function Stream:read(max)
	local src = self.src
	local p = src[src.i]
	if not p or self.closed then
		return nil, "eof"
	end
	if #p > max then
		src[src.i] = p:sub(max + 1)
		return p:sub(1, max)
	end
	src.i = src.i + 1
	return p
end

function Stream:write(s)
	if self.closed then
		return nil, "closed"
	end
	self.out[#self.out + 1] = s
	return true
end

function Stream:shutdown()
	return true
end

function Stream:close()
	self.closed = true
	return true
end

function Stream:info()
	return {
		peer = { family = 2, addr = "192.0.2.1", port = 40000 },
		["local"] = { family = 2, addr = "192.0.2.2", port = 443 },
	}
end

function Stream:output()
	return table.concat(self.out)
end

-- A stream that reads the pieces in turn, then the end of the stream,
-- and keeps what is written. Streams on one list of pieces share it:
-- each reads on from where the last one stopped.
function M.stream(pieces)
	pieces.i = pieces.i or 1
	return setmetatable({ src = pieces, out = {} }, Stream)
end

--[[- Checks that out is a series of responses that mhttp.parse takes,
one for each method in turn, and returns their heads with `body`. It
raises on a bad response. A cut at the end is not an error: a server closes the
connection mid-body to show that a response failed.
]]
function M.responses(out, methods)
	local p = parse.new("response")
	for _, m in ipairs(methods) do
		p:expect(m)
	end
	p:feed(out)
	p:eof()
	local heads = {}
	while true do
		local ev, err = p:next()
		if err then
			if err == parse.EOF then
				return heads
			end
			if err.code == "truncated" then
				return heads
			end
			if err.code == "closed" then
				local extra = p:rest()
				if extra ~= "" then
					error(("bytes after a response that closes: %q"):format(extra:sub(1, 200)), 0)
				end
				return heads
			end
			error(("server output does not parse: %s: %q"):format(err.message, out:sub(1, 2000)), 0)
		end
		if not ev then
			return heads
		end
		if ev.type == "head" and ev.status >= 200 then
			heads[#heads + 1] = ev
			ev.body = ""
		elseif ev.type == "data" then
			heads[#heads].body = heads[#heads].body .. ev.data
		elseif ev.type == "done" and ev.tunnel then
			return heads
		end
	end
end

return M
