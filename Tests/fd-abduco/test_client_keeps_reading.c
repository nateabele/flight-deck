/* Tests/fd-abduco/test_client_keeps_reading.c — a fake daemon that behaves the
 * way every fd-abduco daemon older than 2026-11-14 does: once a client attaches
 * it writes replay at it with blocking writes and reads nothing until it is
 * done. The real attach client, with input arriving all the while, must keep
 * reading that replay and then deliver every byte of its input.
 *
 * Those daemons outlive an app update, so the attach client is the only half
 * of the pair a new build replaces at once. The client used to send with
 * write_all(), which spins on EAGAIN without reading: once its input filled
 * the two socket buffers it stopped draining the replay, the daemon's write
 * never finished, and the pair spun at full CPU for good (tab 274366EE,
 * 2026-11-14).
 *
 * argv: <socket path> <input bytes the client is given> <seconds of replay>
 * Exit 0 when all input arrived; 1 on a deadlock or lost input. */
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

static double now(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

/* Blocking read of exactly `len` bytes (SO_RCVTIMEO bounds it). */
static int read_exact(int fd, void *buf, size_t len) {
	size_t got = 0;
	while (got < len) {
		ssize_t n = read(fd, (char *)buf + got, len - got);
		if (n > 0)
			got += (size_t)n;
		else if (n == -1 && errno == EINTR)
			continue;
		else
			return -1;
	}
	return 0;
}

static int read_packet(int fd, Packet *p) {
	if (read_exact(fd, p, offsetof(Packet, u)) != 0 || p->len > sizeof p->u.msg)
		return -1;
	return p->len ? read_exact(fd, p->u.msg, p->len) : 0;
}

int main(int argc, char **argv) {
	assert(argc >= 4);
	const char *path = argv[1];
	long want = strtol(argv[2], NULL, 10);
	double replay_secs = strtod(argv[3], NULL);

	int ls = socket(AF_UNIX, SOCK_STREAM, 0);
	struct sockaddr_un a;
	memset(&a, 0, sizeof a);
	a.sun_family = AF_UNIX;
	strncpy(a.sun_path, path, sizeof a.sun_path - 1);
	unlink(path);
	assert(bind(ls, (struct sockaddr *)&a, sizeof a) == 0);
	assert(listen(ls, 1) == 0);
	printf("listening\n");
	fflush(stdout);

	int fd = accept(ls, NULL, NULL);
	assert(fd >= 0);
	/* Long enough that a loaded machine cannot pass for a deadlock; a real
	 * deadlock never ends, so any bound catches it. */
	struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);

	/* The client's handshake: MSG_ATTACH, then MSG_RESIZE, which is what
	 * starts a real daemon's replay. */
	Packet p;
	int resized = 0;
	while (!resized) {
		if (read_packet(fd, &p) != 0) {
			fprintf(stderr, "client never completed the attach handshake\n");
			return 1;
		}
		resized = p.type == MSG_RESIZE;
	}

	/* The old daemon's replay: blocking writes, no reads, for as long as it
	 * takes. A write that cannot complete in 5 s means the client has stopped
	 * reading. */
	Packet r;
	memset(&r, 0, sizeof r);
	r.type = MSG_CONTENT;
	r.len = sizeof r.u.msg;
	memset(r.u.msg, 'r', r.len);
	size_t size = offsetof(Packet, u) + r.len;
	long written = 0;
	for (double end = now() + replay_secs; now() < end; written++) {
		ssize_t n = write(fd, &r, size);
		if (n != (ssize_t)size) {
			fprintf(stderr,
				"deadlock: the client stopped reading the replay after %ld packets "
				"(it blocks sending its input to a daemon that is not reading)\n", written);
			return 1;
		}
	}

	/* Replay done: now read, as the old daemon does, and count the input. */
	long got = 0;
	while (got < want) {
		if (read_packet(fd, &p) != 0) {
			fprintf(stderr, "input lost: %ld of %ld bytes arrived\n", got, want);
			return 1;
		}
		if (p.type == MSG_CONTENT)
			got += (long)p.len;
	}

	/* Let the client go the way a real exit does. */
	Packet x;
	memset(&x, 0, sizeof x);
	x.type = MSG_EXIT;
	x.len = sizeof x.u.i;
	x.u.i = 0;
	write(fd, &x, offsetof(Packet, u) + x.len);
	printf("client kept reading (%ld replay packets) and delivered all %ld input bytes\n", written, got);
	return 0;
}
