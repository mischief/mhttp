/* SPDX-License-Identifier: ISC */

/*
 * A byte buffer that mhttp.sys makes and the C modules share. It holds
 * len bytes of data, at most cap. Lua code reads it with sub.
 */

#ifndef MHTTP_BUF_H
#define MHTTP_BUF_H

#include <stddef.h>

#define MHTTP_BUF "mhttp.buf"

struct mhttp_buf {
	size_t	cap;
	size_t	len;
	char	data[];
};

#endif
