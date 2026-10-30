/* SPDX-License-Identifier: ISC */

/*
 * System calls that luaposix lacks, for servers that start as root:
 * setgroups, chroot, and on OpenBSD pledge, unveil and setproctitle.
 * Each returns true, or nil and the error. A call the system lacks
 * returns nil and "unsupported". Also poll and a monotonic clock that
 * make no Lua tables, for the event loop.
 */

#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include <sys/types.h>

#include <errno.h>
#include <grp.h>
#include <limits.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <lua.h>
#include <lauxlib.h>

#include "buf.h"

static int
result(lua_State *L, int rv)
{
	if (rv == 0) {
		lua_pushboolean(L, 1);
		return 1;
	}
	lua_pushnil(L);
	lua_pushstring(L, strerror(errno));
	return 2;
}

#if !defined(__OpenBSD__)
static int
unsupported(lua_State *L)
{
	lua_pushnil(L);
	lua_pushliteral(L, "unsupported");
	return 2;
}
#endif

/* setgroups({gid, ...}) */
static int
l_setgroups(lua_State *L)
{
	lua_Integer i, n;
	gid_t *gids;
	int rv, saved;

	luaL_checktype(L, 1, LUA_TTABLE);
	n = luaL_len(L, 1);
	if (n < 0 || n > 65536)
		return luaL_argerror(L, 1, "too many groups");
	gids = calloc(n > 0 ? (size_t)n : 1, sizeof(*gids));
	if (gids == NULL)
		return result(L, -1);
	for (i = 0; i < n; i++) {
		lua_geti(L, 1, i + 1);
		gids[i] = (gid_t)luaL_checkinteger(L, -1);
		lua_pop(L, 1);
	}
	rv = setgroups((size_t)n, gids);
	saved = errno;
	free(gids);
	errno = saved;
	return result(L, rv);
}

static int
l_chroot(lua_State *L)
{
	return result(L, chroot(luaL_checkstring(L, 1)));
}

/* pledge(promises[, execpromises]) */
static int
l_pledge(lua_State *L)
{
#if defined(__OpenBSD__)
	return result(L, pledge(luaL_optstring(L, 1, NULL),
	    luaL_optstring(L, 2, NULL)));
#else
	return unsupported(L);
#endif
}

/* unveil(path, permissions), or unveil() to lock */
static int
l_unveil(lua_State *L)
{
#if defined(__OpenBSD__)
	return result(L, unveil(luaL_optstring(L, 1, NULL),
	    luaL_optstring(L, 2, NULL)));
#else
	return unsupported(L);
#endif
}

/* setproctitle(title): the system puts the program name first */
static int
l_setproctitle(lua_State *L)
{
#if defined(__OpenBSD__) || defined(__FreeBSD__) || defined(__NetBSD__)
	setproctitle("%s", luaL_checkstring(L, 1));
	lua_pushboolean(L, 1);
	return 1;
#else
	return unsupported(L);
#endif
}

/*
 * poll(fds, n, ms, ready): fds holds n pairs of fd and want, where want
 * is 1 to read and 2 to write. Puts the numbers of the entries that can
 * go on or have an error in ready, and returns how many there are. On
 * an error it returns nil, the error and errno.
 */
static int
l_poll(lua_State *L)
{
	static struct pollfd *pfd;
	static lua_Integer cap;
	struct pollfd *np;
	lua_Integer i, k, n;
	int ms, want;

	luaL_checktype(L, 1, LUA_TTABLE);
	n = luaL_checkinteger(L, 2);
	ms = (int)luaL_checkinteger(L, 3);
	luaL_checktype(L, 4, LUA_TTABLE);
	luaL_argcheck(L, n >= 0 && n <= INT_MAX / 2, 2, "bad count");
	if (n > cap) {
		if ((np = realloc(pfd, n * sizeof(*pfd))) == NULL)
			return luaL_error(L, "out of memory");
		pfd = np;
		cap = n;
	}
	for (i = 0; i < n; i++) {
		lua_rawgeti(L, 1, 2 * i + 1);
		lua_rawgeti(L, 1, 2 * i + 2);
		pfd[i].fd = (int)lua_tointeger(L, -2);
		want = (int)lua_tointeger(L, -1);
		pfd[i].events = want == 1 ? POLLIN : POLLOUT;
		pfd[i].revents = 0;
		lua_pop(L, 2);
	}
	if (poll(pfd, (nfds_t)n, ms) == -1) {
		lua_pushnil(L);
		lua_pushstring(L, strerror(errno));
		lua_pushinteger(L, errno);
		return 3;
	}
	for (i = 0, k = 0; i < n; i++) {
		if (pfd[i].revents &
		    (pfd[i].events | POLLERR | POLLHUP | POLLNVAL)) {
			lua_pushinteger(L, i + 1);
			lua_rawseti(L, 4, ++k);
		}
	}
	lua_pushinteger(L, k);
	return 1;
}

/* buffer(cap): a buffer for read_into and write_some */
static int
l_buffer(lua_State *L)
{
	lua_Integer cap = luaL_checkinteger(L, 1);
	struct mhttp_buf *b;

	luaL_argcheck(L, cap > 0 && cap <= INT_MAX, 1, "bad size");
	b = lua_newuserdatauv(L, sizeof(*b) + (size_t)cap, 0);
	b->cap = (size_t)cap;
	b->len = 0;
	luaL_setmetatable(L, MHTTP_BUF);
	return 1;
}

/* b:sub([i[, j]]): bytes i to j of the data, as string.sub */
static int
buf_sub(lua_State *L)
{
	struct mhttp_buf *b = luaL_checkudata(L, 1, MHTTP_BUF);
	lua_Integer len = (lua_Integer)b->len;
	lua_Integer i = luaL_optinteger(L, 2, 1);
	lua_Integer j = luaL_optinteger(L, 3, -1);

	if (i < 0)
		i = i < -len ? 1 : len + i + 1;
	else if (i == 0)
		i = 1;
	if (j < 0)
		j = len + j + 1;
	else if (j > len)
		j = len;
	if (i > j)
		lua_pushliteral(L, "");
	else
		lua_pushlstring(L, b->data + i - 1, (size_t)(j - i + 1));
	return 1;
}

/* b:set(src[, i]): copies bytes i to the end of src into b */
static int
buf_set(lua_State *L)
{
	struct mhttp_buf *b = luaL_checkudata(L, 1, MHTTP_BUF);
	struct mhttp_buf *src = luaL_checkudata(L, 2, MHTTP_BUF);
	lua_Integer i = luaL_optinteger(L, 3, 1);
	size_t n;

	luaL_argcheck(L, i >= 1 && (size_t)i <= src->len + 1, 3, "out of range");
	n = src->len - (size_t)(i - 1);
	luaL_argcheck(L, n <= b->cap, 2, "too large");
	memmove(b->data, src->data + i - 1, n);
	b->len = n;
	return 0;
}

static int
buf_len(lua_State *L)
{
	struct mhttp_buf *b = luaL_checkudata(L, 1, MHTTP_BUF);

	lua_pushinteger(L, (lua_Integer)b->len);
	return 1;
}

/*
 * The error results of a read or a write: nil, the message and
 * errno. EAGAIN gives "wouldblock" with no strerror call.
 */
static int
ioerr(lua_State *L)
{
	int e = errno;

	lua_pushnil(L);
	if (e == EAGAIN || e == EWOULDBLOCK)
		lua_pushliteral(L, "wouldblock");
	else
		lua_pushstring(L, strerror(e));
	lua_pushinteger(L, e);
	return 3;
}

/* read_into(fd, b): reads into b, and returns the count, 0 at the end */
static int
l_read_into(lua_State *L)
{
	int fd = (int)luaL_checkinteger(L, 1);
	struct mhttp_buf *b = luaL_checkudata(L, 2, MHTTP_BUF);
	ssize_t n;

	b->len = 0;
	if ((n = read(fd, b->data, b->cap)) == -1)
		return ioerr(L);
	b->len = (size_t)n;
	lua_pushinteger(L, n);
	return 1;
}

/* write_some(fd, b[, i]): one write of bytes i to the end of b */
static int
l_write_some(lua_State *L)
{
	int fd = (int)luaL_checkinteger(L, 1);
	struct mhttp_buf *b = luaL_checkudata(L, 2, MHTTP_BUF);
	lua_Integer i = luaL_optinteger(L, 3, 1);
	ssize_t n;

	luaL_argcheck(L, i >= 1 && (size_t)i <= b->len + 1, 3, "out of range");
	n = write(fd, b->data + i - 1, b->len - (size_t)(i - 1));
	if (n == -1)
		return ioerr(L);
	lua_pushinteger(L, n);
	return 1;
}

/* write(fd, s[, i]): one write of bytes i to the end of s */
static int
l_write(lua_State *L)
{
	int fd = (int)luaL_checkinteger(L, 1);
	size_t len;
	const char *s = luaL_checklstring(L, 2, &len);
	lua_Integer i = luaL_optinteger(L, 3, 1);
	ssize_t n;

	luaL_argcheck(L, i >= 1 && (size_t)i <= len + 1, 3, "out of range");
	if ((n = write(fd, s + i - 1, len - (size_t)(i - 1))) == -1)
		return ioerr(L);
	lua_pushinteger(L, n);
	return 1;
}

/* now(): seconds on the monotonic clock */
static int
l_now(lua_State *L)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	lua_pushnumber(L, (lua_Number)ts.tv_sec + ts.tv_nsec / 1e9);
	return 1;
}

static const luaL_Reg funcs[] = {
	{"setgroups", l_setgroups},
	{"chroot", l_chroot},
	{"pledge", l_pledge},
	{"unveil", l_unveil},
	{"setproctitle", l_setproctitle},
	{"poll", l_poll},
	{"now", l_now},
	{"buffer", l_buffer},
	{"read_into", l_read_into},
	{"write_some", l_write_some},
	{"write", l_write},
	{NULL, NULL},
};

void	mhttp_poller_open(lua_State *);

int
luaopen_mhttp_sys(lua_State *L)
{
	static const luaL_Reg buf_methods[] = {
		{"sub", buf_sub},
		{"len", buf_len},
		{"set", buf_set},
		{NULL, NULL},
	};

	if (luaL_newmetatable(L, MHTTP_BUF)) {
		luaL_newlib(L, buf_methods);
		lua_setfield(L, -2, "__index");
		lua_pushcfunction(L, buf_len);
		lua_setfield(L, -2, "__len");
	}
	lua_pop(L, 1);
	luaL_newlib(L, funcs);
	mhttp_poller_open(L);
	return 1;
}
