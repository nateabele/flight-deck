/* Tests/fd-abduco/test_backlog_clients.c — the clients for
 * run_backlog_recovery_test.sh, one mode each:
 *
 *   stuck  <sock>          attach fully, then never read again
 *   typist <sock> <bytes>  MSG_ATTACH only (so it is sent nothing), then type
 *                          <bytes> of input; prints how many went out in 10 s
 *   probe  <sock>          attach and report whether any replay arrives in 5 s
 *
 * Together they reach the daemon's worst case: a client so far behind that
 * the daemon has stopped reading the pty, a child blocked writing to that
 * pty and so not reading its input, and input arriving anyway. */
#include <assert.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include "protocol.h"

static int send_pkt(int fd, unsigned int type, const void *payload, size_t len) {
	Packet p;
	memset(&p, 0, sizeof p);
	p.type = type;
	p.len = len;
	if (payload && len)
		memcpy(p.u.msg, payload, len);
	size_t size = offsetof(Packet, u) + len;
	return write(fd, &p, size) == (ssize_t)size ? 0 : -1;
}

static int connect_to(const char *path) {
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	assert(fd >= 0);
	struct sockaddr_un a;
	memset(&a, 0, sizeof a);
	a.sun_family = AF_UNIX;
	strncpy(a.sun_path, path, sizeof a.sun_path - 1);
	assert(connect(fd, (struct sockaddr *)&a, sizeof a) == 0);
	return fd;
}

static void attach(int fd) {
	int flags = 0;
	assert(send_pkt(fd, MSG_ATTACH, &flags, sizeof flags) == 0);
	struct winsize ws;
	memset(&ws, 0, sizeof ws);
	ws.ws_row = 24;
	ws.ws_col = 80;
	assert(send_pkt(fd, MSG_RESIZE, &ws, sizeof ws) == 0);
}

int main(int argc, char **argv) {
	assert(argc >= 3);
	const char *mode = argv[1];
	int fd = connect_to(argv[2]);

	if (strcmp(mode, "stuck") == 0) {
		attach(fd);
		for (;;)
			pause();
	}

	if (strcmp(mode, "typist") == 0) {
		assert(argc >= 4);
		long want = strtol(argv[3], NULL, 10), sent = 0;
		int flags = 0;
		assert(send_pkt(fd, MSG_ATTACH, &flags, sizeof flags) == 0);
		struct timeval tv = { .tv_sec = 0, .tv_usec = 500000 };
		setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
		static char chunk[1024];
		memset(chunk, 'i', sizeof chunk);
		time_t end = time(NULL) + 10;
		while (sent < want && time(NULL) < end) {
			size_t n = (size_t)(want - sent) < sizeof chunk ? (size_t)(want - sent) : sizeof chunk;
			if (send_pkt(fd, MSG_CONTENT, chunk, n) == 0)
				sent += (long)n;
		}
		printf("%ld\n", sent);
		fflush(stdout);
		for (;;)
			pause();
	}

	if (strcmp(mode, "probe") == 0) {
		attach(fd);
		struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		char buf[4096];
		ssize_t n = read(fd, buf, sizeof buf);
		printf("%zd\n", n > 0 ? n : 0);
		return 0;
	}
	return 2;
}
