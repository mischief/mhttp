/* SPDX-License-Identifier: ISC */

/*
 * mhttp.sys.poller: one-shot readiness on kqueue or epoll. arm(fd, want)
 * watches fd once (want 1 read, 2 write); an event ends the watch.
 * disarm ends a watch that did not fire; forget(fd) comes before close.
 * wait(ms, out) puts pairs of fd and want in out and returns the count.
 * kqueue sends the arms with the next wait; epoll keeps a mask per fd.
 */

#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include <sys/types.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <lua.h>
#include <lauxlib.h>

#if defined(__OpenBSD__) || defined(__FreeBSD__) || defined(__NetBSD__) || \
    defined(__APPLE__)
#define USE_KQUEUE
#define KIND "kqueue"
#include <sys/event.h>
#include <sys/time.h>
#elif defined(__linux__)
#define USE_EPOLL
#define KIND "epoll"
#include <sys/epoll.h>
#endif

#define POLLER "mhttp.sys.poller"

#if defined(USE_KQUEUE) || defined(USE_EPOLL)

struct poller {
	int		 fd;
#ifdef USE_KQUEUE
	struct kevent	*chg;		/* arms for the next wait */
	int		 nchg, cchg;
	struct kevent	*ev;
	int		 cev;
#else
	unsigned char	*mask;		/* per fd: 1 read, 2 write, 4 added */
	int		 cmask;
	struct epoll_event *ev;
	int		 cev;
	int		*now;		/* fds that epoll refuses: ready at once */
	int		 nnow, cnow;
#endif
};

/* Grows *p to at least n elements of size sz. */
static int
grow(lua_State *L, void **p, int *cap, int n, size_t sz)
{
	void *np;
	int c = *cap ? *cap : 64;

	if (n <= *cap)
		return 1;
	while (c < n)
		c *= 2;
	if ((np = realloc(*p, (size_t)c * sz)) == NULL)
		return luaL_error(L, "out of memory");
	*p = np;
	*cap = c;
	return 1;
}

static struct poller *
check(lua_State *L)
{
	struct poller *p = luaL_checkudata(L, 1, POLLER);

	if (p->fd == -1)
		luaL_error(L, "poller is closed");
	return p;
}

static int
checkwant(lua_State *L, int idx)
{
	int w = (int)luaL_checkinteger(L, idx);

	luaL_argcheck(L, w == 1 || w == 2, idx, "want must be 1 or 2");
	return w;
}

#ifdef USE_KQUEUE

static int
p_arm(lua_State *L)
{
	struct poller *p = check(L);
	int fd = (int)luaL_checkinteger(L, 2), want = checkwant(L, 3);

	grow(L, (void **)&p->chg, &p->cchg, p->nchg + 1, sizeof(*p->chg));
	EV_SET(&p->chg[p->nchg], fd, want == 1 ? EVFILT_READ : EVFILT_WRITE,
	    EV_ADD | EV_ONESHOT, 0, 0, 0);
	p->nchg++;
	return 0;
}

/* Removes queued arms of fd, of one filter or of all when filt is 0. */
static int
unqueue(struct poller *p, int fd, int filt)
{
	int i, j, n = 0;

	for (i = j = 0; i < p->nchg; i++) {
		if ((int)p->chg[i].ident == fd &&
		    (filt == 0 || p->chg[i].filter == filt)) {
			n++;
			continue;
		}
		p->chg[j++] = p->chg[i];
	}
	p->nchg = j;
	return n;
}

static int
p_disarm(lua_State *L)
{
	struct poller *p = check(L);
	int fd = (int)luaL_checkinteger(L, 2), want = checkwant(L, 3);
	int filt = want == 1 ? EVFILT_READ : EVFILT_WRITE;
	struct kevent kev;

	if (unqueue(p, fd, filt))
		return 0;
	EV_SET(&kev, fd, filt, EV_DELETE, 0, 0, 0);
	(void)kevent(p->fd, &kev, 1, NULL, 0, NULL);
	return 0;
}

/* The kernel drops the events of an fd when it closes. */
static int
p_forget(lua_State *L)
{
	struct poller *p = check(L);

	unqueue(p, (int)luaL_checkinteger(L, 2), 0);
	return 0;
}

static int
p_wait(lua_State *L)
{
	struct poller *p = check(L);
	lua_Integer ms = luaL_checkinteger(L, 2);
	struct timespec ts, *tsp = NULL;
	int i, n, k = 0;

	luaL_checktype(L, 3, LUA_TTABLE);
	/* Room for an error entry for each arm, and for events. */
	grow(L, (void **)&p->ev, &p->cev, p->nchg + 64, sizeof(*p->ev));
	if (ms >= 0) {
		ts.tv_sec = ms / 1000;
		ts.tv_nsec = (ms % 1000) * 1000000;
		tsp = &ts;
	}
	n = kevent(p->fd, p->chg, p->nchg, p->ev, p->cev, tsp);
	p->nchg = 0;
	if (n == -1) {
		lua_pushnil(L);
		lua_pushstring(L, strerror(errno));
		lua_pushinteger(L, errno);
		return 3;
	}
	/* An error entry, such as for a bad fd, reads as ready too. */
	for (i = 0; i < n; i++) {
		lua_pushinteger(L, (lua_Integer)p->ev[i].ident);
		lua_rawseti(L, 3, 2 * k + 1);
		lua_pushinteger(L, p->ev[i].filter == EVFILT_READ ? 1 : 2);
		lua_rawseti(L, 3, 2 * k + 2);
		k++;
	}
	lua_pushinteger(L, k);
	return 1;
}

#else /* USE_EPOLL */

static int
setmask(lua_State *L, struct poller *p, int fd, int m)
{
	struct epoll_event ev;
	int op;

	grow(L, (void **)&p->mask, &p->cmask, fd + 1, 1);
	memset(&ev, 0, sizeof(ev));
	ev.events = EPOLLONESHOT | ((m & 1) ? EPOLLIN | EPOLLRDHUP : 0) |
	    ((m & 2) ? EPOLLOUT : 0);
	ev.data.fd = fd;
	op = (p->mask[fd] & 4) ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
	if (epoll_ctl(p->fd, op, fd, &ev) == -1) {
		if (op == EPOLL_CTL_ADD && errno == EEXIST)
			op = EPOLL_CTL_MOD;
		else if (op == EPOLL_CTL_MOD && errno == ENOENT)
			op = EPOLL_CTL_ADD;
		else
			return -1;
		if (epoll_ctl(p->fd, op, fd, &ev) == -1)
			return -1;
	}
	p->mask[fd] = (unsigned char)(4 | m);
	return 0;
}

static int
p_arm(lua_State *L)
{
	struct poller *p = check(L);
	int fd = (int)luaL_checkinteger(L, 2), want = checkwant(L, 3);
	int m;

	luaL_argcheck(L, fd >= 0, 2, "bad fd");
	grow(L, (void **)&p->mask, &p->cmask, fd + 1, 1);
	m = (p->mask[fd] & 3) | want;
	if (setmask(L, p, fd, m) == -1) {
		/* A regular file, or a bad fd: the next wait reports it. */
		grow(L, (void **)&p->now, &p->cnow, p->nnow + 2, sizeof(int));
		p->now[p->nnow++] = fd;
		p->now[p->nnow++] = want;
	}
	return 0;
}

static int
p_disarm(lua_State *L)
{
	struct poller *p = check(L);
	int fd = (int)luaL_checkinteger(L, 2), want = checkwant(L, 3);

	if (fd < 0 || fd >= p->cmask || !(p->mask[fd] & want))
		return 0;
	(void)setmask(L, p, fd, p->mask[fd] & 3 & ~want);
	return 0;
}

static int
p_forget(lua_State *L)
{
	struct poller *p = check(L);
	int fd = (int)luaL_checkinteger(L, 2), i, j;

	if (fd >= 0 && fd < p->cmask && (p->mask[fd] & 4))
		(void)epoll_ctl(p->fd, EPOLL_CTL_DEL, fd, NULL);
	if (fd >= 0 && fd < p->cmask)
		p->mask[fd] = 0;
	for (i = j = 0; i < p->nnow; i += 2) {
		if (p->now[i] == fd)
			continue;
		p->now[j++] = p->now[i];
		p->now[j++] = p->now[i + 1];
	}
	p->nnow = j;
	return 0;
}

static void
put(lua_State *L, int *k, int fd, int want)
{
	lua_pushinteger(L, fd);
	lua_rawseti(L, 3, 2 * *k + 1);
	lua_pushinteger(L, want);
	lua_rawseti(L, 3, 2 * *k + 2);
	(*k)++;
}

static int
p_wait(lua_State *L)
{
	struct poller *p = check(L);
	lua_Integer ms = luaL_checkinteger(L, 2);
	int i, n, k = 0, fd, m, got;
	uint32_t e;

	luaL_checktype(L, 3, LUA_TTABLE);
	grow(L, (void **)&p->ev, &p->cev, 64, sizeof(*p->ev));
	if (p->nnow > 0)
		ms = 0;
	n = epoll_wait(p->fd, p->ev, p->cev, ms < 0 ? -1 : (int)ms);
	if (n == -1) {
		lua_pushnil(L);
		lua_pushstring(L, strerror(errno));
		lua_pushinteger(L, errno);
		return 3;
	}
	for (i = 0; i < p->nnow; i += 2)
		put(L, &k, p->now[i], p->now[i + 1]);
	p->nnow = 0;
	for (i = 0; i < n; i++) {
		fd = p->ev[i].data.fd;
		e = p->ev[i].events;
		m = fd < p->cmask ? p->mask[fd] & 3 : 0;
		got = 0;
		if ((m & 1) && (e & (EPOLLIN | EPOLLRDHUP | EPOLLERR | EPOLLHUP)))
			got |= 1;
		if ((m & 2) && (e & (EPOLLOUT | EPOLLERR | EPOLLHUP)))
			got |= 2;
		if (got & 1)
			put(L, &k, fd, 1);
		if (got & 2)
			put(L, &k, fd, 2);
		/* One shot disables the whole fd: arm again what is left. */
		if (fd < p->cmask) {
			p->mask[fd] = 4;
			if (m & ~got)
				(void)setmask(L, p, fd, m & ~got);
		}
	}
	lua_pushinteger(L, k);
	return 1;
}

#endif

static int
p_close(lua_State *L)
{
	struct poller *p = luaL_checkudata(L, 1, POLLER);

	if (p->fd != -1) {
		close(p->fd);
		p->fd = -1;
	}
	free(p->ev);
	p->ev = NULL;
#ifdef USE_KQUEUE
	free(p->chg);
	p->chg = NULL;
#else
	free(p->mask);
	free(p->now);
	p->mask = NULL;
	p->now = NULL;
#endif
	return 0;
}

/* poller() returns a poller, or nil and the error. */
static int
l_poller(lua_State *L)
{
	struct poller *p = lua_newuserdatauv(L, sizeof(*p), 0);

	memset(p, 0, sizeof(*p));
	p->fd = -1;
	luaL_setmetatable(L, POLLER);
#ifdef USE_KQUEUE
	p->fd = kqueue();
#else
	p->fd = epoll_create1(EPOLL_CLOEXEC);
#endif
	if (p->fd == -1) {
		lua_pushnil(L);
		lua_pushstring(L, strerror(errno));
		return 2;
	}
	return 1;
}

static const luaL_Reg methods[] = {
	{"arm", p_arm},
	{"disarm", p_disarm},
	{"forget", p_forget},
	{"wait", p_wait},
	{"close", p_close},
	{NULL, NULL},
};

/* Adds poller to the module table on the top of the stack. */
void
mhttp_poller_open(lua_State *L)
{
	luaL_newmetatable(L, POLLER);
	luaL_newlib(L, methods);
	lua_pushliteral(L, KIND);
	lua_setfield(L, -2, "kind");
	lua_setfield(L, -2, "__index");
	lua_pushcfunction(L, p_close);
	lua_setfield(L, -2, "__gc");
	lua_pop(L, 1);
	lua_pushcfunction(L, l_poller);
	lua_setfield(L, -2, "poller");
}

#else

void
mhttp_poller_open(lua_State *L)
{
	(void)L;
}

#endif
