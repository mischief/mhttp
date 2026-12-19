-- SPDX-License-Identifier: ISC
-- The fast field pass of mhttp.parse gives the same fields, and the
-- same error, as the line-by-line pass, on random field blocks.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local parse = require("mhttp.parse")

local function upval(f, name)
	for i = 1, 255 do
		local n, v = debug.getupvalue(f, i)
		if not n then
			return nil
		elseif n == name then
			return v
		end
	end
end

local fields = upval(getmetatable(parse.new("request")).__index.st_head, "fields")
local slow = fields and upval(fields, "fields_slow")
if not slow then
	tap.ok(false, "find fields and fields_slow in mhttp.parse")
	tap.done()
	return
end

local ALPHA = { "a", "B", "-", "x", ":", " ", "\t", "\r", "\n", "\r\n", "\r\n", "\r\n",
	"\0", "\1", "\127", "\200", "\255", "(", "\"", "v", "1", "~", "\v", "\f" }
local NAMES = { "Host", "X-A", "content-type", "a~b" }

local function show(h, why, status)
	if not h then
		return "error " .. tostring(why) .. " " .. tostring(status)
	end
	local t = {}
	for i = 1, h.n do
		t[#t + 1] = table.concat(h[i], "\0")
	end
	return table.concat(t, "|")
end

math.randomseed(1)
local differ, first = 0, nil
for _ = 1, 50000 do
	local t = {}
	for _ = 1, math.random(1, 5) do
		local line = {}
		if math.random() < 0.7 then
			line[1] = NAMES[math.random(#NAMES)] .. ":"
		end
		for _ = 1, math.random(0, 12) do
			line[#line + 1] = ALPHA[math.random(#ALPHA)]
		end
		t[#t + 1] = table.concat(line) .. "\r\n"
	end
	local s, max = table.concat(t), math.random(1, 6)
	if show(fields(s, 1, max)) ~= show(slow(s, 1, max)) then
		differ = differ + 1
		first = first or s
	end
end
tap.is(differ, 0, "the fast and the slow field pass agree")
if first then
	tap.diag(("first difference: %q"):format(first))
end
tap.done()
