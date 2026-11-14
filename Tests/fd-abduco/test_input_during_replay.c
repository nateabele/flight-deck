/* Tests/fd-abduco/test_input_during_replay.c — what a client types while its
 * attach replay is still being sent must reach the session's child at once,
 * not after the replay finishes.
 *
 * The failure this pins (2026-11-14): a release swap re-attached every tab at
 * once, and each daemon pushed its replay ring (up to 4 MiB) into a client that
 * read it slowly. The daemon sent it with write_all(), which spins on EAGAIN
 * and returns to select() only when the last byte is out. So for the whole
 * replay it forwarded no client input. A phone prompt typed into a claude tab
 * at that point -- Ctrl+U, the paste, and the Return 2 s later -- sat in the
 * socket for six minutes and reached claude as one chunk, so claude folded the
 * Return into the text and nothing was submitted. When the client blocks on
 * sending while the daemon blocks on the replay, neither ever reads again: a
 * live pair was found spinning at ~1.5 cores 20 minutes after the swap.
 *
 * This client attaches to a session holding a large ring, deliberately never
 * reads the replay, and types a line. The child writes that line to a file.
 * The file must appear while the replay is still undrained. Then the client
 * drains and checks the replay arrived complete and correctly framed, so a fix
 * that buffers the replay cannot lose or reorder any of it.
 *
 * With a fourth argument N, the client types N bytes instead of one line --
 * more than the two socket buffers hold together. That is the live deadlock:
 * a client that cannot send stops reading, so a daemon that reads no input
 * until its replay is sent never finishes sending it. The child then copies
 * N bytes of raw input to the file, and every send must go through.
 *
 * argv: <socket> <file the child writes to> <expected replay 'X' count> [N] */
#include <assert.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include "protocol.h"

/* Mirrors abduco.c's packet framing (queue_packet()): header (everything up
 * to `u`) plus the first `len` bytes of the union, as one write. */
static int send_pkt(int fd, unsigned int type, const void *payload, size_t len) {
	Packet p;
	memset(&p, 0, sizeof p);
	p.type = type;
	p.len = len;
	if (payload && len)
		memcpy(p.u.msg, payload, len);
	size_t size = offsetof(Packet, u) + len;
	ssize_t n = write(fd, &p, size);
	return n == (ssize_t)size ? 0 : -1;
}

/* Blocking read of exactly `len` bytes, bounded by the socket's SO_RCVTIMEO.
 * Returns 1 on success, 0 on a clean timeout before the first byte (the stream
 * went quiet), -1 on a timeout mid-read or an error -- a torn packet. */
static int read_exact(int fd, void *buf, size_t len) {
	size_t got = 0;
	while (got < len) {
		ssize_t n = read(fd, (char *)buf + got, len - got);
		if (n > 0) {
			got += (size_t)n;
			continue;
		}
		if (n == -1 && errno == EINTR)
			continue;
		if (n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) && got == 0)
			return 0;
		return -1;
	}
	return 1;
}

static int file_exists(const char *path) {
	struct stat st;
	return stat(path, &st) == 0;
}

int main(int argc, char **argv) {
	assert(argc >= 4);
	const char *sock = argv[1];
	const char *mark = argv[2];
	long want_x = strtol(argv[3], NULL, 10);

	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	assert(fd >= 0);
	struct sockaddr_un a;
	memset(&a, 0, sizeof a);
	a.sun_family = AF_UNIX;
	strncpy(a.sun_path, sock, sizeof a.sun_path - 1);
	assert(connect(fd, (struct sockaddr *)&a, sizeof a) == 0);

	/* A send that cannot complete must fail the test, not hang it. */
	struct timeval stv = { .tv_sec = 2, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &stv, sizeof stv);

	/* The real handshake (client.c: MSG_ATTACH, then MSG_RESIZE). MSG_RESIZE
	 * is what starts the replay. */
	int flags = 0;
	assert(send_pkt(fd, MSG_ATTACH, &flags, sizeof flags) == 0);
	struct winsize ws;
	memset(&ws, 0, sizeof ws);
	ws.ws_row = 24;
	ws.ws_col = 80;
	assert(send_pkt(fd, MSG_RESIZE, &ws, sizeof ws) == 0);

	/* Let the daemon fill this socket with replay it cannot finish sending. */
	usleep(300000);

	long bulk = argc >= 5 ? strtol(argv[4], NULL, 10) : 0;
	if (bulk > 0) {
		static char chunk[1024];
		memset(chunk, 'i', sizeof chunk);
		for (long sent = 0; sent < bulk; ) {
			size_t n = (size_t)(bulk - sent) < sizeof chunk ? (size_t)(bulk - sent) : sizeof chunk;
			if (send_pkt(fd, MSG_CONTENT, chunk, n) != 0) {
				fprintf(stderr,
					"input stalled after %ld of %ld bytes: the daemon stopped reading this "
					"client while its replay was undrained (%s)\n",
					sent, bulk, strerror(errno));
				return 1;
			}
			sent += (long)n;
		}
	} else {
		const char line[] = "PING-42\n";
		if (send_pkt(fd, MSG_CONTENT, line, sizeof line - 1) != 0) {
			fprintf(stderr, "could not even send the line: %s\n", strerror(errno));
			return 1;
		}
	}

	/* Still reading nothing: the replay stays undrained the whole time. The
	 * broken daemon never delivers, so the bound only has to outlast a loaded
	 * machine; 3 s missed once at a load average of 310 (a release swap's
	 * reattach storm on the same Mac). */
	int delivered = 0;
	for (int i = 0; i < 200 && !delivered; i++) {
		if (file_exists(mark))
			delivered = 1;
		else
			usleep(50000);
	}
	if (!delivered) {
		fprintf(stderr,
			"input typed during an undrained attach replay never reached the session "
			"within 10 s (the daemon forwards no client input until the whole replay is sent)\n");
		return 1;
	}

	/* Now drain, parsing real packet framing, and check the replay is whole. */
	struct timeval rtv = { .tv_sec = 1, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof rtv);
	long seen_x = 0, packets = 0;
	for (;;) {
		Packet p;
		size_t header = offsetof(Packet, u);
		int r = read_exact(fd, &p, header);
		if (r == 0)
			break;
		if (r < 0 || p.len > sizeof p.u.msg) {
			fprintf(stderr, "torn or malformed packet after %ld packets (len=%zu)\n", packets, p.len);
			return 1;
		}
		if (p.len > 0 && read_exact(fd, p.u.msg, p.len) != 1) {
			fprintf(stderr, "packet body cut short after %ld packets\n", packets);
			return 1;
		}
		packets++;
		if (p.type == MSG_CONTENT)
			for (size_t i = 0; i < p.len; i++)
				if (p.u.msg[i] == 'X')
					seen_x++;
	}
	close(fd);

	if (seen_x != want_x) {
		fprintf(stderr, "replay incomplete: %ld of %ld bytes arrived\n", seen_x, want_x);
		return 1;
	}
	printf("input during replay OK (%s delivered before the replay drained; %ld replay bytes intact in %ld packets)\n",
	       bulk > 0 ? "bulk input" : "line", seen_x, packets);
	return 0;
}
