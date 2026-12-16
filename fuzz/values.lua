-- SPDX-License-Identifier: ISC
-- The parsers of single values that come from peers: URLs and
-- references, percent-coding, queries, dates, token lists and router
-- paths, with round trips. Input: a mode byte, then the value. In mode
-- 1 a NUL splits the base URL from the reference.
local url = require("mhttp.url")
local date = require("mhttp.date")
local headers = require("mhttp.headers")
local syntax = require("mhttp.syntax")
local router = require("mhttp.router")

local PARTS = { "scheme", "userinfo", "host", "port", "path", "query", "fragment" }

local function same(a, b, what)
	for _, k in ipairs(PARTS) do
		if a[k] ~= b[k] then
			error(("%s: %s %q ~= %q"):format(what, k, tostring(a[k]), tostring(b[k])), 0)
		end
	end
end

-- A parsed URL must come back the same from its string form.
local function round_trip(u, what)
	if not u.host and u.path:sub(1, 2) == "//" then
		return
	end
	local s = url.format(u)
	local v = assert(url.parse(s), what .. ": format gives a URL that does not parse: " .. s)
	same(u, v, what)
end

local function no_dots(path)
	for seg in path:gmatch("[^/]+") do
		assert(seg ~= "." and seg ~= "..", "dot segment left in " .. path)
	end
end

local r = router.new()
local found = function() end
r:route("GET", "/", found)
r:route("GET", "/a/{x}", found)
r:route("GET", "/a/{x:%d+}/b", found)
r:route("POST", "/a/lit", found)
r:route("GET", "/s/*rest", found)
r:mount("/m", router.new())

local modes = {
	function(s)
		local u = url.parse(s)
		if u then
			round_trip(u, "parse")
			if u.host and u.scheme then
				url.authority(u)
				url.target(u)
			end
		end
	end,
	function(s)
		local base, ref = s:match("^([^%z]*)%z(.*)$")
		if not base then
			base, ref = "http://a.test/b/c?q", s
		end
		local b, rr = url.parse(base), url.parse(ref)
		local t = b and b.scheme and url.resolve(b, ref)
		if t then
			-- An empty reference keeps the base path as it is.
			if rr.path ~= "" then
				no_dots(t.path)
			end
			round_trip(t, "resolve")
		end
	end,
	function(s)
		assert(url.decode(url.encode(s)) == s, "decode(encode(s)) ~= s")
		assert(url.decode(url.encode(s, "/:@")) == s, "decode(encode(s, safe)) ~= s")
		local d = url.decode(s, true)
		if d then
			url.encode(d)
		end
		url.query(s)
		no_dots(url.remove_dots("/" .. s))
	end,
	function(s)
		local t = date.parse(s)
		if t and t >= 0 and t < 253402300800 then
			assert(date.parse(date.format(t)) == t, "date does not round trip: " .. s)
		end
	end,
	function(s)
		if syntax.is_value(s) then
			local h = headers.new({ { "Connection", s }, { "X", s } })
			h:tokens("connection")
			h:has_token("connection", "close")
			h:strip_hop_by_hop()
		end
		syntax.split_list(s)
		syntax.is_host(s)
		syntax.is_target(s)
		syntax.is_token(s)
	end,
	function(s)
		r:find("GET", s)
		r:find("POST", s)
		r:find("OPTIONS", s)
	end,
}

return function(s)
	if #s < 1 then
		return
	end
	modes[s:byte(1) % #modes + 1](s:sub(2))
end
