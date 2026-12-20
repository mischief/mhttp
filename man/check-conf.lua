-- SPDX-License-Identifier: ISC
-- Checks that mhttpx.conf.5 has an ".It Ic NAME" entry for each field
-- that mhttpx accepts. Usage: lua check-conf.lua mhttpx.conf.5

local daemon = require("mhttpx.daemon")
local rules = require("mhttpx.rules")

local path = assert(arg[1], "usage: check-conf.lua PAGE")
local page = assert(io.open(path))
local documented = {}
for line in page:lines() do
	local list = line:match("^%.It Ic (.*)")
	if list then
		-- ".It Ic proxy , static , cgi" names several fields.
		for name in list:gmatch("[%w_]+") do
			documented[name] = true
		end
	end
end
page:close()

local missing = {}
local function need(set, where)
	for name in pairs(set) do
		if not documented[name] then
			missing[#missing + 1] = where .. " " .. name
		end
	end
end
need(daemon.FIELDS, "config")
need(rules.ROUTE, "path")
need(rules.SITE, "site")
need({ http = true, https = true, metrics = true }, "listen")

table.sort(missing)
for _, m in ipairs(missing) do
	print("undocumented: " .. m)
end
os.exit(#missing == 0 and 0 or 1)
