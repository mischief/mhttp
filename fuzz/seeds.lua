-- SPDX-License-Identifier: ISC
-- Writes the seed corpus: lua5.4 fuzz/seeds.lua, from the source root.
-- Each target reads its own layout; see the comment at its top.

local REQ = {
	"GET /p/abc HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /n/12 HTTP/1.1\r\nHost: a\r\n\r\nHEAD /n/3 HTTP/1.1\r\nHost: a\r\n\r\n",
	"POST /body HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello",
	"POST /stream/x%2fy HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5;e=1\r\nhello\r\n0\r\nT: v\r\n\r\n",
	"PUT /stream/ HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\nabc",
	"GET /inform HTTP/1.1\r\nHost: a\r\n\r\nGET /close HTTP/1.0\r\nHost: a\r\n\r\n",
	"OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\nOPTIONS /p/x HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /p/%2e%2e HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n",
	"GET http://a/p/q?x=1 HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /ws HTTP/1.1\r\nHost: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\nrest",
	"CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\n",
}

local RES = {
	"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi",
	"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\nT: v\r\n\r\n",
	"HTTP/1.0 200 OK\r\n\r\nbody until close",
	"HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\nConnection: upgrade\r\n\r\nraw",
	"HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\n\r\n",
	"HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n",
	"HTTP/1.1 302 Found\r\nLocation: /next?a=b\r\nContent-Length: 0\r\n\r\n",
	"HTTP/1.1 301 Moved\r\nLocation: http://b.test:8080/x\r\nContent-Length: 0\r\n\r\n",
}

local function put(target, name, data)
	os.execute("mkdir -p fuzz/corpus/" .. target)
	local f = assert(io.open(("fuzz/corpus/%s/seed-%s"):format(target, name), "wb"))
	f:write(data)
	f:close()
end

local seeds = {}

-- A byte for the piece sizes, then the client bytes.
seeds.server = function()
	for i, s in ipairs(REQ) do
		put("server", i, string.char(i * 37 % 256) .. s)
	end
end

local STATIC = {
	"GET /a.txt HTTP/1.1\r\nHost: a\r\nRange: bytes=10-19\r\n\r\n",
	"GET /a.txt HTTP/1.1\r\nHost: a\r\nRange: bytes=-5\r\nIf-Range: Sat, 03 Feb 2001 04:05:06 GMT\r\n\r\n",
	"HEAD /a.txt HTTP/1.1\r\nHost: a\r\nAccept-Encoding: gzip\r\n\r\nGET /sub/x.txt HTTP/1.1\r\nHost: a\r\nAccept-Encoding: gzip\r\n\r\n",
	"GET /a.txt HTTP/1.1\r\nHost: a\r\nIf-None-Match: \"x\", *\r\n\r\nGET /a.txt HTTP/1.1\r\nHost: a\r\nIf-Modified-Since: Sun, 06 Nov 1994 08:49:37 GMT\r\n\r\n",
	"GET /a.txt HTTP/1.1\r\nHost: a\r\nIf-Match: \"y\"\r\nIf-Unmodified-Since: Sunday, 06-Nov-94 08:49:37 GMT\r\n\r\n",
	"GET /sub HTTP/1.1\r\nHost: a\r\n\r\nGET /sub/ HTTP/1.1\r\nHost: a\r\n\r\nGET /?q HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /out HTTP/1.1\r\nHost: a\r\n\r\nGET /up/secret.txt HTTP/1.1\r\nHost: a\r\n\r\nGET /%2e%2e/secret.txt HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /files/in.txt HTTP/1.1\r\nHost: a\r\n\r\nGET /files/.env HTTP/1.1\r\nHost: a\r\n\r\nGET /files/sub/deeper/ HTTP/1.1\r\nHost: a\r\n\r\n",
	"GET /a.txt%00.html HTTP/1.1\r\nHost: a\r\n\r\nGET //a.txt HTTP/1.1\r\nHost: a\r\n\r\nGET /empty HTTP/1.1\r\nHost: a\r\nRange: bytes=0-\r\n\r\n",
}

-- A byte for the piece sizes, then the client bytes.
seeds.static = function()
	for i, s in ipairs(STATIC) do
		put("static", i, string.char(i * 53 % 256) .. s)
	end
end

-- A byte for the piece sizes, a mode byte (see fuzz/client.lua), then
-- the upstream bytes.
seeds.client = function()
	for i, s in ipairs(RES) do
		put("client", i, string.char(i * 29 % 256, (i * 0x35) % 256) .. s .. RES[(i % #RES) + 1])
	end
	put("client", "redirect", "\7\x30HTTP/1.1 302 Found\r\nLocation: //other.test/x\r\n"
		.. "Content-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
	put("client", "same", "\7\x10HTTP/1.1 307 Again\r\nLocation: /next\r\n"
		.. "Content-Length: 0\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
end

-- A mode byte (see fuzz/values.lua), then the value.
seeds.values = function()
	local v = {
		"\0http://user:pw@Host.test:8080/a/./b/../c?x=1&y=%20#f",
		"\0https://[::1]:443/p", "\0mailto:a@b", "\0//no.scheme/x", "\0/rel/../x",
		"\1http://a.test/b/c/d;p?q\0../../g", "\1http://a.test\0g?y#s",
		"\1http://a/b\0//other/x/./y", "\1http://a/b/c\0https:..",
		"\2a b+c%2F%zz/..", "\2k=v&k2=%41;x", "\2%00%ff",
		"\3Sun, 06 Nov 1994 08:49:37 GMT", "\3Sunday, 06-Nov-94 08:49:37 GMT",
		"\3Sun Nov  6 08:49:37 1994", "\3Sat, 31 Feb 9999 23:59:60 GMT",
		"\4keep-alive, Upgrade, , close", "\4\"q, x\", y",
		"\5/a/12/b", "\5/s/x%2F..%2fy", "\5/a/lit", "\5/m/x", "\5//",
	}
	for i, s in ipairs(v) do
		put("values", i, s)
	end
end

-- A byte for the piece sizes, a mode byte (see fuzz/mhttpx.lua), the
-- client bytes, "\0UP\0", the upstream bytes.
seeds.mhttpx = function()
	local H = "Host: %s\r\n"
	local function get(host, path, extra)
		return ("GET %s HTTP/1.1\r\n" .. H .. (extra or "") .. "\r\n"):format(path, host)
	end
	local cases = {
		{ get("app.test", "/x?y=1", "X-Forwarded-For: 10.0.0.1, 10.0.0.2\r\nX-Drop: 1\r\n"), RES[1] },
		{ get("a.app.test", "/api/v1/q", "Connection: Upgrade\r\nUpgrade: websocket\r\n"),
			"HTTP/1.1 101 Switching Protocols\r\nConnection: upgrade\r\nUpgrade: websocket\r\n\r\nframes" },
		{ "POST /api/p HTTP/1.1\r\nHost: app.test\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", RES[2] },
		{ get("app.test", "/ws") .. get("app.test", "/a"), RES[3] },
		{ get("files.test", "/go/x") .. get("files.test", "/gone") .. get("files.test", "/quiet"), "" },
		{ get("files.test", "/sub/") .. get("files.test", "/fn/a/b"), "" },
		{ get("x.wild.test:80", "/") .. get("plain.test.", "/") .. get("nope.test", "/"), "" },
		{ get("files.test", "/.well-known/acme-challenge/tok") .. get("app.test", "http://app.test/abs"), "" },
		{ "GET / HTTP/1.0\r\n\r\n", "" },
	}
	for i, c in ipairs(cases) do
		for m = 0, 3 do
			put("mhttpx", i .. "-" .. m, string.char(i * 41 % 256, m) .. c[1] .. "\0UP\0" .. c[2])
		end
	end
end

-- parse: a mode byte (see fuzz/parse.lua), then one message stream.
seeds.parse = function()
	for i, s in ipairs(REQ) do
		put("parse", "req" .. i, string.char((i * 8) % 256) .. s)
	end
	for i, s in ipairs(RES) do
		put("parse", "res" .. i, string.char((i * 8 + 1) % 256) .. s)
	end
end

local want = arg[1]
for name, fn in pairs(seeds) do
	if not want or want == name then
		fn()
	end
end
return { REQ = REQ, RES = RES }
