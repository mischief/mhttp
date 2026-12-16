-- SPDX-License-Identifier: ISC
-- The C buffers of mhttp.sys under ASan: read_into from a pipe, sub,
-- set, write_some and write, with indexes that the input picks. sub
-- must agree with string.sub. Input: ops of 9 bytes (op, two signed
-- 32-bit indexes), with data for read_into after a "\0D\0".
local sys = require("mhttp.sys")
local unistd = require("posix.unistd")

local r, w = assert(unistd.pipe())
local null = assert(io.open("/dev/null", "w"))
local null_fd = require("posix.stdio").fileno(null)
local EDGE = { 0, 1, -1, 2, -2, math.maxinteger, math.mininteger, 1 << 31, -(1 << 31) }

local function index(s, at)
	local v = string.unpack("<i4", s, at)
	if v % 7 == 0 then
		return EDGE[(v // 7) % #EDGE + 1]
	end
	return v % 70000 - 35000
end

return function(s)
	local ops, data = s, ""
	local cut = s:find("\0D\0", 1, true)
	if cut then
		ops, data = s:sub(1, cut - 1), s:sub(cut + 3)
	end
	if #ops < 2 then
		return
	end
	local cap = string.unpack("<I2", ops) % 4096 + 1
	local a, b = sys.buffer(cap), sys.buffer(cap)
	local mirror, other = "", ""
	local pos = 1
	for at = 3, #ops - 8, 9 do
		local op, i, j = ops:byte(at) % 6, index(ops, at + 1), index(ops, at + 5)
		if op == 0 then
			local piece = data:sub(pos, pos + cap - 1)
			pos = pos + #piece
			if piece ~= "" then
				assert(unistd.write(w, piece) == #piece)
				local n = assert(sys.read_into(r, a))
				mirror = piece:sub(1, n)
			end
		elseif op == 1 then
			assert(a:sub(i, j) == mirror:sub(i, j), "sub differs from string.sub")
			assert(a:sub(i) == mirror:sub(i), "sub without j differs")
		elseif op == 2 then
			if pcall(b.set, b, a, i) then
				other = mirror:sub(i)
			end
			assert(b:sub() == other and b:len() == #other, "set copied the wrong bytes")
		elseif op == 3 then
			pcall(sys.write_some, null_fd, a, i)
		elseif op == 4 then
			pcall(sys.write, null_fd, mirror, i)
		else
			a, b, mirror, other = b, a, other, mirror
		end
		assert(a:len() == #mirror, "len differs")
	end
end
