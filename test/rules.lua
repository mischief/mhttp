-- SPDX-License-Identifier: ISC
-- mhttpx.rules: rewrite sets the path that the action sees.
package.path = "./?.lua;./?/init.lua;./test/?.lua;" .. package.path

local tap = require("tap")
local server = require("mhttp.server")
local rules = require("mhttpx.rules")

-- A stream in memory that gives one request, then eof.
local function stream(input)
	local s = { out = {} }
	function s:read()
		local d = input
		input = nil
		if d then
			return d
		end
		return nil, "eof"
	end
	function s:write(d)
		self.out[#self.out + 1] = d
		return true
	end
	function s:close()
		return true
	end
	function s:info()
		return { peer = { family = 2, addr = "192.0.2.1", port = 40000 } }
	end
	return s
end

-- The upstream URLs that the proxy asks the client for.
local asked = {}
local fake = { request = function(_, o)
	asked[#asked + 1] = o.url
	return nil, { kind = "connect", message = "no upstream here" }
end }

-- An action that shows what it sees.
local function show(req, res)
	return res:send(200, ("%s %s %s %s"):format(req.target, req.path,
		tostring(req.route_path), tostring(req.base)))
end

local function compile(site)
	site.host = "t"
	return rules.compile({ sites = { site } },
		{ kind = "http", client = fake, on_error = function() end })
end

-- Sends GET target to the handler h. Returns the status, the body and req.
local function get(h, target)
	local seen
	local srv = server.new({ handler = function(req, res)
		seen = req
		return h(req, res)
	end, on_error = function() end })
	local s = stream("GET " .. target .. " HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n")
	srv:serve(s)
	local out = table.concat(s.out)
	return tonumber(out:match("^HTTP/1.1 (%d+)")), out:match("\r\n\r\n(.*)$"), seen
end

local h = compile({
	["/c898/a.mkv"] = { handler = show, rewrite = "/media/video/x.mkv" },
	["/movies/*"] = { handler = show, strip = true, rewrite = "/media/video" },
	["/slash/*"] = { handler = show, strip = true, rewrite = "/media/" },
	["/empty"] = { handler = show, strip = "/empty", rewrite = "/media/video" },
	["/eslash"] = { handler = show, strip = "/eslash", rewrite = "/media/" },
	["/root/*"] = { handler = show, strip = true, rewrite = "/" },
	["/all/*"] = { handler = show, rewrite = "/one" },
	["/all/keep/*"] = { rewrite = false },
	["/m/*"] = { handler = show, rewrite = function(req)
		local name = req.path:match("^/m/([%w_-]+)%.mkv$")
		return name and "/media/video/" .. name .. ".mkv"
	end },
	["/bad/*"] = { handler = show, rewrite = function() return "nope" end },
	["/g/*"] = { handler = show, rewrite = { "^/g/(.+)%.mkv$", "/media/%1.mkv" } },
	["/plain/*"] = { handler = show, strip = true },
})

local function body(target)
	local _, b = get(h, target)
	return b
end

tap.is(body("/c898/a.mkv"), "/media/video/x.mkv /media/video/x.mkv /media/video/x.mkv nil",
	"an exact rewrite")
tap.is(body("/c898/a.mkv?t=1"), "/media/video/x.mkv?t=1 /media/video/x.mkv /media/video/x.mkv nil",
	"an exact rewrite keeps the query")
tap.is(body("/movies/a.mkv?t=1"), "/media/video/a.mkv?t=1 /media/video/a.mkv /media/video/a.mkv nil",
	"strip and rewrite")
tap.is(body("/movies/sub/a.mkv"), "/media/video/sub/a.mkv /media/video/sub/a.mkv /media/video/sub/a.mkv nil",
	"strip and rewrite, deeper")
tap.is(body("/movies/"), "/media/video/ /media/video/ /media/video/ nil", "the rest is a slash")
tap.is(body("/empty"), "/media/video /media/video /media/video nil", "the rest is empty")
tap.is(body("/slash/a"), "/media/a /media/a /media/a nil", "a rewrite with a trailing slash")
tap.is(body("/eslash"), "/media/ /media/ /media/ nil", "a trailing slash and no rest")
tap.is(body("/root/a?q"), "/a?q /a /a nil", "a rewrite of /")
tap.is(body("/all/x"), "/one /one /one nil", "a rewrite without strip replaces the path")
tap.is(body("/all/keep/x"), "/all/keep/x /all/keep/x nil nil", "rewrite = false drops a parent rewrite")
tap.is(body("/m/b.mkv?x=1"), "/media/video/b.mkv?x=1 /media/video/b.mkv /media/video/b.mkv nil",
	"a function gives the path")
tap.is(body("/m/b.txt"), "/m/b.txt /m/b.txt nil nil", "a function gives nil")
local st, _, req = get(h, "/bad/x")
tap.is(st, 500, "a function that gives no path is a 500")
tap.is(req.target, "/bad/x", "and the target stays")
tap.is(body("/g/c.mkv"), "/media/c.mkv /media/c.mkv /media/c.mkv nil", "a gsub pair")
tap.is(body("/g/c.txt"), "/g/c.txt /g/c.txt nil nil", "a gsub pair that does not match")
tap.is(body("/plain/a"), "/plain/a /plain/a /a /plain", "strip without rewrite")
_, _, req = get(h, "/movies/a?t=1")
tap.is(req.original_target, "/movies/a?t=1", "the original target stays for the log")
tap.is(req.original_path, "/movies/a", "the original path stays for the log")

-- The proxy asks for the rewritten target.
h = compile({
	["/c898/a.mkv"] = { proxy = "http://127.0.0.1:9", rewrite = "/media/x.mkv" },
	["/movies/*"] = { proxy = "http://127.0.0.1:9/", strip = true, rewrite = "/media" },
})
get(h, "/c898/a.mkv?t=2")
get(h, "/movies/b.mkv")
tap.is(asked[1], "http://127.0.0.1:9/media/x.mkv?t=2", "the proxy sends the rewrite")
tap.is(asked[2], "http://127.0.0.1:9/media/b.mkv", "the proxy sends the stripped rewrite")

-- A static action cannot leave its root through a rewrite.
h = compile({ ["/s/*"] = { static = "test", rewrite = { "^/s/(.*)$", "/%1" } } })
tap.is((get(h, "/s/rules.lua")), 200, "static serves the rewrite")
tap.is((get(h, "/s/%2e%2e/meson.build")), 404, "an encoded .. does not leave the root")
tap.is((get(h, "/s/..%2fmeson.build")), 404, "an encoded slash does not leave the root")

local function bad(site, want, name)
	local ok, err = pcall(compile, site)
	tap.ok(not ok and tostring(err):find(want, 1, true), name)
	if ok or not tostring(err):find(want, 1, true) then
		tap.diag(tostring(err))
	end
end
bad({ proxy = "http://127.0.0.1:9/api" }, "cannot have a path", "a proxy URL with a path")
bad({ proxy = "https://h/a/" }, "cannot have a path", "a proxy URL with a path and slash")
tap.ok(pcall(compile, { proxy = "http://h/" }), "a proxy URL with only a slash")
tap.ok(pcall(compile, { proxy = "unix:/run/a.sock" }), "a unix proxy URL")
bad({ ["/a"] = { status = 200, rewrite = "a" } }, "rewrite must be", "a rewrite that is not a path")
bad({ ["/a"] = { status = 200, rewrite = 3 } }, "rewrite must be", "a rewrite that is a number")
bad({ ["/a"] = { status = 200, rewrite = { "^/a" } } }, "rewrite must be", "a gsub pair without a replacement")

tap.done()
