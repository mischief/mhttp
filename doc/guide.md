# mhttp guide

This guide shows how to write HTTP servers and clients with mhttp. For
the programs, see the man pages: mhttpd(8), mhttpx(8) and
mhttpx.conf(5). For the layers and the stream contract, see DESIGN.md.

## Install

mhttp needs Lua 5.4, luaposix and libtls. libtls is in OpenBSD base. On
Linux, install libretls (Debian `libtls-dev`, Gentoo
`dev-libs/libretls`).

```sh
luarocks --lua-version 5.4 install --dev mhttp
```

Or build and install with meson:

```sh
meson setup build
meson test -C build
meson install -C build
```

## A first server

```lua
local server = require("mhttp.server")
local loop = require("mhttp.io.poll").new()

local srv = server.new({ handler = function(req, res)
	res:send(200, "hello " .. req.path .. "\n")
end })

loop:serve(assert(loop:listen("127.0.0.1", 8080)), srv)
loop:run()
```

`server.new` makes a server. The server reads requests from one
connection, calls the handler for each, and writes the responses. It
does not accept connections or run a loop. Here `mhttp.io.poll` does
that: it runs each connection in its own coroutine, so one process
serves many connections. See [I/O backends](#io-backends) for other
loops.

The handler runs in the task of its connection. When it does I/O
through the loop, other connections continue. When it blocks, for
example in `os.execute`, all connections stop.

## Requests

A handler gets `req` and `res`. `req` has these fields:

| field | value |
|---|---|
| `method` | "GET", "POST" and so on |
| `target` | the request target as sent, such as "/a/b?x=1" |
| `path` | the path, still percent-encoded, such as "/a/b" |
| `query` | the query without "?", or nil |
| `version` | "1.0" or "1.1" |
| `headers` | the header fields, an `mhttp.headers` list |
| `peer` | `{ addr = ..., port = ... }` of the client |
| `stream_info` | the stream info, with `tls` for a TLS connection |

Header names ignore case. `get` joins repeated fields with ", ", except
Set-Cookie:

```lua
local ua = req.headers:get("user-agent")
local all = req.headers:get_all("x-forwarded-for")
if req.headers:has_token("connection", "close") then ... end
```

To read a query string, use `mhttp.url`:

```lua
local url = require("mhttp.url")
local q = url.query(req.query)   -- q.name is the first value of "name"
local name = q.name or "world"
```

## Responses

`res:send` sends a whole response:

```lua
res:send(200, "ok\n")
res:send(404, "not found\n", { ["Content-Type"] = "text/plain" })
res:send(201, json, { { "Content-Type", "application/json" },
                      { "Location", "/items/7" } })
```

The third argument is a table of fields, or a list of `{name, value}`
pairs when the order or repeated names matter. You can also set
`res.headers` before you send:

```lua
res.headers:set("Cache-Control", "no-store")
res.headers:add("Set-Cookie", "a=1")
res.headers:add("Set-Cookie", "b=2")
res:send(200, body)
```

The server owns the framing. Set Content-Length or nothing, never
Transfer-Encoding. The server adds Date. A response to HEAD has no body,
but keeps the Content-Length of the body that GET would send.

To stream a large or slow body, use `start`, `write` and `finish`.
Without Content-Length, the body is chunked on HTTP/1.1:

```lua
res:start(200, { ["Content-Type"] = "text/plain" })
for i = 1, 10 do
	local ok, err = res:write(("line %d\n"):format(i))
	if not ok then return end   -- the client left
end
res:finish()
```

`finish(data, trailers)` can send trailer fields on a chunked body.
`res:inform(103, h)` sends an informational response, such as Early
Hints, before the final one. `res:abort()` closes the connection
without an end to the body, so the client sees that the body is short.

When a handler raises an error, the server sends 500 if no response has
started, and closes the connection. `on_error` in `server.new` gets the
error. The default writes it to standard error. A handler that returns
without a response also gets a 500. When a handler starts a response
and does not finish it, the server finishes it.

## Routing

`mhttp.router` picks a handler by method and path:

```lua
local router = require("mhttp.router")

local r = router.new()
r:get("/", function(req, res) res:send(200, "home\n") end)
r:get("/paste/{id:%x+}", function(req, res)
	res:send(200, "paste " .. req.params.id .. "\n")
end)
r:post("/paste", create)
r:get("/files/*path", static_files)

local srv = server.new({ handler = r:handler() })
```

A template segment can be:

- literal text, such as `paste`
- `{name}`: one segment, decoded into `req.params.name`
- `{name:pattern}`: one segment that matches a Lua pattern
- `*name`: the rest of the path, decoded, and possibly empty

The most specific route wins, in any order of calls: literal, then
pattern, then parameter, then rest. A path that has a route for
another method gets 405 with Allow. HEAD uses the GET route. A path
with a "." or ".." segment gets 400.

`r:use(fn)` adds middleware, `fn(req, res, next)`. It calls `next()` to
go on, or answers the request itself:

```lua
r:use(function(req, res, nxt)
	if not req.headers:get("authorization") then
		return res:send(401, "", { ["WWW-Authenticate"] = 'Basic realm="x"' })
	end
	return nxt()
end)
```

`r:mount("/api", api)` sends requests under "/api" to another router.
That router sees the rest of the path, and `req.base` holds "/api".

## Request bodies

The server reads a body only when the handler reads it. Read the whole
body:

```lua
local body, err = req:body()
if not body then
	return res:send(err.status or 400, err.message .. "\n")
end
```

Or read it in pieces, so that memory does not grow with its size:

```lua
while true do
	local piece, err = req:read()
	if err then return res:send(err.status or 400, err.message .. "\n") end
	if not piece then break end
	out:write(piece)
end
```

`req:spool()` writes the body to a temporary file and returns the file
and its size. `req:spool({ path = "/var/tmp/upload" })` writes to a
path you choose.

The default body limit is 16 MiB. A body over the limit gives an error
with status 413. Set the limit in `server.new({ max_body = n })`, or for
one request with `req:set_max_body(n)` before the first read. When the
client sends `Expect: 100-continue`, the first read sends 100 Continue,
if the declared length is within the limit.

When a handler answers without reading the body, the server reads and
drops a small rest. When the rest is larger than 64 KiB, it closes the
connection.

## The client

```lua
local client = require("mhttp.client")

local c = client.new()
local res, err = c:get("http://example.com/")
if not res then
	error(err.kind .. ": " .. err.message)
end
print(res.status, res.headers:get("content-type"), #res.body)
```

`c:request` sends any request:

```lua
local res, err = c:request({
	method = "POST",
	url = "http://127.0.0.1:8080/paste",
	headers = { ["Content-Type"] = "text/plain" },
	body = "hello",
	timeout = 10,
	follow = 3,   -- follow up to 3 redirects
})
```

An error is a table with `kind` and `message`. `kind` is "url",
"connect", "timeout", "io", "protocol", "body" or "redirect".

The client keeps idle connections in a pool, by origin, and uses them
again. `c:close()` closes them.

For a large response, read it in pieces:

```lua
local res = assert(c:request({ url = u, stream = true }))
while true do
	local piece, err = res:read()
	if err then error(err.message) end
	if not piece then break end
	out:write(piece)
end
```

Or give a `sink(piece, res)` function. For a large request body, give a
function that returns the pieces and then nil. Set `length` when you
know the size; else the body is chunked.

The default client blocks the process while it waits. Under a loop,
give it the loop's connector, so a wait parks only the task:

```lua
local c = client.new({
	connect = function(host, port, opts) return loop:connect(host, port, opts) end,
})
```

The default name lookup, getaddrinfo(3), blocks the process. Under a
loop, give a `resolve` function, or use addresses. `mhttp.io.luv` and
`mhttp.io.event` have resolvers that do not block.

## I/O backends

The server and the client use only a small stream interface: `read`,
`write` and `close`, with a deadline. A backend makes streams and waits
for them. Pick one:

| module | use it when |
|---|---|
| `mhttp.io.posix` | one connection at a time, blocking; tests and scripts |
| `mhttp.io.poll` | many connections in one process, with only luaposix |
| `mhttp.io.event` | the program uses the `event` library |
| `mhttp.io.luv` | the program uses luv |

`mhttp.io.posix` blocks:

```lua
local posix = require("mhttp.io.posix")
local l = assert(posix.listen("127.0.0.1", 8080))
while true do
	srv:serve(l:accept())
end
```

`mhttp.io.poll` uses kqueue or epoll when they are present, else
poll(2). Its loop has `spawn`, `sleep`, `connect`, `listen`, `stream`
and `serve`:

```lua
local loop = require("mhttp.io.poll").new({ max_run = 10 })
loop:spawn(function()
	while true do
		loop:sleep(60)
		print("tick")
	end
end)
```

`max_run` makes a task fail when it runs that many seconds without a
yield, so one stuck task does not stop the others.

`mhttp.io.luv`:

```lua
local uv = require("luv")
local io = require("mhttp.io.luv").new()
io.serve(assert(io.listen("127.0.0.1", 8080)), srv)
uv.run()
```

`mhttp.io.event`:

```lua
local ev = require("event")
local aio = require("mhttp.io.event").new(ev)
local loop = ev.loop()
aio.serve(loop, assert(aio.listen("127.0.0.1", 8080)), srv)
loop:run()
```

A backend waits by a yield from the running coroutine. So a plain
`coroutine.wrap` around code that does I/O takes those yields itself.
Use `mhttp.coro.wrap` there; it passes them to the loop.

## TLS

TLS is a stream layer, so it works on every backend. Give `tls` to
`listen` or `connect`:

```lua
local l = assert(loop:listen("::", 443, { tls = {
	cert = "/etc/ssl/example.org.crt",
	key = "/etc/ssl/private/example.org.key",
} }))
```

For several names, give `certs`, a list of `{cert, key}` pairs. The SNI
name picks one, and the first is the default.

A client verifies the server by default, with the system CA file:

```lua
local c = client.new({
	connect = function(h, p, o) return loop:connect(h, p, o) end,
})
local res = c:get("https://example.org/")
```

Client options go in `client.new({ tls = { ... } })`:

- `ca`, `ca_dir`: a CA file or hashed directory, in place of the
  system file
- `cert`, `key`: a client certificate, for mutual TLS
- `verify = false`: no checks, for tests only
- `verify_cb(info, host)`: a check after the others, for example to pin
  a key

A server asks for client certificates with `client_auth = "optional"`
or `"require"`, and `ca`. The handler finds the result in
`req.stream_info.tls.peer`, with `subject`, `issuer`, `not_before`,
`not_after` and `pem`.

## Files, CGI and proxies

The handlers that mhttpx uses are modules, so a program can use them
too:

```lua
local static = require("mhttp.static")
local cgi = require("mhttp.cgi")
local proxy = require("mhttp.proxy")

r:get("/files/*path", static.handler("/var/www/htdocs", { list = true }))

r:any("/cgi-bin/*path", cgi.handler({
	root = "/var/www/cgi-bin",
	prefix = "/cgi-bin",
	stream = function(fd) return loop:stream(fd) end,
	spawn = function(fn) loop:spawn(fn) end,
	sleep = function(s) loop:sleep(s) end,
}))

r:any("/api/*rest", proxy.handler({
	upstream = "http://10.0.0.2:8080",
	connect = function(h, p, o) return loop:connect(h, p, o) end,
	spawn = function(fn) loop:spawn(fn) end,   -- for WebSockets
	proto = "https",
}))
```

`static` serves `req.params.path` when the router sets it. It answers
conditional requests and byte ranges, and refuses dot files and links
that leave the root. `cgi` without `stream` and `spawn` blocks the
process. `proxy` streams both bodies, and turns an Upgrade, such as a
WebSocket, into a tunnel; that needs `spawn`.

## Metrics

`mhttp.metrics` keeps Prometheus counters, gauges and histograms:

```lua
local metrics = require("mhttp.metrics")

local reg = metrics.new()
local hits = reg:counter("app_hits_total", "pages served", { "page" })
hits:inc({ page = "/" })

-- Request counts, bytes and durations for a handler.
local handler = metrics.instrument(reg, r:handler(), { prefix = "app" })

-- Serve the metrics on a second listener.
loop:serve(assert(loop:listen("127.0.0.1", 9180)),
	server.new({ handler = reg:handler() }))
```

`proxy.handler` and `cgi.handler` add their own metrics when you give
them `metrics = reg`.

## Server options

`server.new` takes these options, with their defaults:

| option | default | meaning |
|---|---|---|
| `handler` | | `handler(req, res)`, required |
| `idle` | 60 | seconds to wait for the first byte of a request |
| `head` | 30 | seconds to read a head |
| `body` | 60 | seconds for each read of a body |
| `write` | 60 | seconds for each write |
| `max_body` | 16 MiB | the body limit |
| `name` | | the Server field |
| `on_error` | stderr | `on_error(err, req)` for handler errors |
| `error_reply` | | `error_reply(e)` gives the body of 4xx and 500 replies |
| `limits` | | parser limits, such as `max_head` and `max_fields` |

`srv:shutdown()` asks each connection to close after its current
request.
