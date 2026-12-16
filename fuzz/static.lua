-- SPDX-License-Identifier: ISC
-- Client bytes into mhttp.static, behind the server and a router. The
-- root holds links that lead out of it and a dot file. No response may
-- hold a byte of the files outside, and each 206 must hold the bytes
-- its Content-Range names. Input: a byte for the piece sizes, then the
-- client bytes.
local server = require("mhttp.server")
local router = require("mhttp.router")
local static = require("mhttp.static")
local unistd = require("posix.unistd")
local lib = require("fuzz.lib")

local SECRET, HIDDEN = "OUTSIDE-THE-ROOT", "DOT-FILE-BODY"

local base = (os.getenv("TMPDIR") or "/tmp") .. "/mhttp-fuzz-static-" .. unistd.getpid()
local root = base .. "/root"
assert(os.execute(("rm -rf '%s' && mkdir -p '%s/sub/deeper'"):format(base, root)))
local function put(path, data)
	local f = assert(io.open(path, "wb"))
	f:write(data)
	f:close()
end
local body = {}
for i = 0, 299 do
	body[#body + 1] = ("%03d"):format(i)
end
local A = table.concat(body)
put(base .. "/secret.txt", SECRET)
put(root .. "/a.txt", A)
put(root .. "/a.txt.gz", A:reverse())
put(root .. "/index.html", "<p>home</p>")
put(root .. "/.env", HIDDEN)
put(root .. "/sub/deeper/b.json", "{}")
put(root .. "/sub/x.txt", "x")
put(root .. "/empty", "")
assert(os.execute(("ln -s ../secret.txt '%s/out'; ln -s .. '%s/up'; ln -s a.txt '%s/in.txt';"
	.. " ln -s ../../secret.txt '%s/sub/x.txt.gz'; touch -d '2001-02-03 04:05:06Z' '%s'/*")
	:format(root, root, root, root, root)))
local FILES = { ["a.txt"] = A, ["in.txt"] = A, ["a.txt.gz"] = A:reverse(), ["index.html"] = "<p>home</p>" }

local plain = static.handler(root, { list = true, gzip = true, cache = "max-age=60" })
local r = router.new({ allow_dots = true, not_found = plain })
r:any("/files/*path", static.handler(root, { index = false }))

local methods
local srv = server.new({
	handler = function(req, res)
		methods[#methods + 1] = req.method
		return r:handle(req, res)
	end,
	on_error = function(err)
		error(err, 0)
	end,
})

-- Checks one 206 against the file it came from.
local function check_range(head, data)
	local a, b, size = (head.headers:get("content-range") or ""):match("^bytes (%d+)%-(%d+)/(%d+)$")
	assert(a, "206 without a byte Content-Range")
	a, b, size = tonumber(a), tonumber(b), tonumber(size)
	assert(a <= b and b < size, "Content-Range out of order")
	assert(#data == b - a + 1, "206 body length differs from its range")
	for _, f in pairs(FILES) do
		if #f == size and f:sub(a + 1, b + 1) == data then
			return
		end
	end
	error("206 body is not the range of a file", 0)
end

return function(s)
	if #s < 1 then
		return
	end
	methods = {}
	local st = lib.stream(lib.pieces(s:sub(2), s:byte(1)))
	srv:serve(st)
	local out = st:output()
	assert(not out:find(SECRET, 1, true), "a file outside the root was served")
	assert(not out:find(HIDDEN, 1, true), "a dot file was served")
	for _, h in ipairs(lib.responses(out, methods)) do
		if h.status == 206 then
			check_range(h, h.body)
		end
	end
end
