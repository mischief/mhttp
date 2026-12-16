-- SPDX-License-Identifier: ISC
-- Client bytes into mhttp.cgi behind the server, and program output
-- back. The program is a shell script that prints a scratch file. The
-- output to the client must parse. Input: a byte for the piece sizes,
-- the client bytes, "\0OUT\0", the program output.
local server = require("mhttp.server")
local cgi = require("mhttp.cgi")
local unistd = require("posix.unistd")
local lib = require("fuzz.lib")

local base = (os.getenv("TMPDIR") or "/tmp") .. "/mhttp-fuzz-cgi-" .. unistd.getpid()
assert(os.execute(("rm -rf '%s' && mkdir -p '%s/bin'"):format(base, base)))
local out_path = fuzz.file("", 2)
local f = assert(io.open(base .. "/bin/prog", "w"))
f:write(("#!/bin/sh\ncat >/dev/null\nexec cat '%s'\n"):format(out_path))
f:close()
assert(os.execute(("chmod 755 '%s/bin/prog'"):format(base)))

local h = cgi.handler({ root = base .. "/bin", timeout = 5 })
local methods
local srv = server.new({
	handler = function(req, res)
		methods[#methods + 1] = req.method
		return h(req, res)
	end,
	on_error = function(err)
		error(err, 0)
	end,
})

return function(s)
	if #s < 1 then
		return
	end
	local down, out = s:sub(2), ""
	local cut = down:find("\0OUT\0", 1, true)
	if cut then
		down, out = down:sub(1, cut - 1), down:sub(cut + 5)
	end
	fuzz.file(out, 2)
	methods = {}
	local st = lib.stream(lib.pieces(down, s:byte(1)))
	srv:serve(st)
	lib.responses(st:output(), methods)
end
