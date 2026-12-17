-- SPDX-License-Identifier: ISC
-- Client bytes into mhttp.server and mhttp.router, in pieces. The
-- handlers read bodies and trailers and answer in several ways. The
-- output must parse as one response for each request. The high bit of
-- the first byte picks the server with an error_reply hook.
local server = require("mhttp.server")
local router = require("mhttp.router")
local lib = require("fuzz.lib")

local methods
local r = router.new()
r:route("GET", "/p/{id}", function(req, res)
	return res:send(200, req.params.id)
end)
r:route("GET", "/n/{n:%d+}", function(req, res)
	return res:send(200, req.params.n, { { "X-N", req.params.n } })
end)
r:route("POST", "/body", function(req, res)
	local b, err = req:body(4096)
	if not b then
		return res:send(err.status or 400, err.message)
	end
	return res:send(200, b)
end)
r:any("/stream/*rest", function(req, res)
	res:start(200)
	while true do
		local s, err = req:read()
		if not s then
			res:finish(err and "" or req.params.rest, req.trailers)
			return
		end
		res:write(s)
		-- It reads ahead into the parser; the next request must survive.
		req:closed()
	end
end)
r:route("GET", "/inform", function(_, res)
	res:inform(103, { { "Link", "</a>; rel=preload" } })
	return res:send(204)
end)
r:route("GET", "/close", function(_, res)
	res.close = true
	return res:send(200, "bye")
end)

local opts = {
	handler = function(req, res)
		methods[#methods + 1] = req.method
		return r:handle(req, res)
	end,
	on_error = function(err)
		error(err, 0)
	end,
	drain = 1024,
}
local srv = server.new(opts)
-- The same with an error_reply hook, which gives JSON.
opts.error_reply = function(e)
	return ('{"error":%q,"code":%q}'):format(e.message, tostring(e.code)),
		{ { "Content-Type", "application/json" }, { "X-Status", tostring(e.status) } }
end
local srv_hook = server.new(opts)

return function(s)
	if #s < 1 then
		return
	end
	methods = {}
	local st = lib.stream(lib.pieces(s:sub(2), s:byte(1)))
	local which = s:byte(1) & 128 == 0 and srv or srv_hook
	which:serve(st)
	lib.responses(st:output(), methods)
end
