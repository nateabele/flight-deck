/*
 * Vendored from martanne/abduco @ e76729a2df45ecabe72a423e925ed876f66235d6 (tag v0.6): server.c
 * Flight Deck fork ("fd-abduco") -- see vendor/fd-abduco/PROVENANCE.md.
 *
 * Copyright (c) 2013-2016 Marc André Tanner <mat at brain-dump.org>
 *
 * Permission to use, copy, modify, and/or distribute this software for any
 * purpose with or without fee is hereby granted, provided that the above
 * copyright notice and this permission notice appear in all copies.
 *
 * THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
 * WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
 * MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
 * ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
 * WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
 * ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
 * OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
 */
#define FD_SET_MAX(fd, set, maxfd) do { \
		FD_SET(fd, set);        \
		if (fd > maxfd)         \
			maxfd = fd;     \
	} while (0)

static Client *client_malloc(int socket) {
	Client *c = calloc(1, sizeof(Client));
	if (!c)
		return NULL;
	c->socket = socket;
	return c;
}

static void client_free(Client *c) {
	if (c && c->socket > 0)
		close(c->socket);
	if (c)
		bq_release(&c->out);
	free(c);
}

static void server_sink_client() {
	if (!server.clients || !server.clients->next)
		return;
	Client *target = server.clients;
	server.clients = target->next;
	Client *dst = server.clients;
	while (dst->next)
		dst = dst->next;
	target->next = NULL;
	dst->next = target;
}

static void server_mark_socket_exec(bool exec, bool usr) {
	struct stat sb;
	if (stat(sockaddr.sun_path, &sb) == -1)
		return;
	mode_t mode = sb.st_mode;
	mode_t flag = usr ? S_IXUSR : S_IXGRP;
	if (exec)
		mode |= flag;
	else
		mode &= ~flag;
	chmod(sockaddr.sun_path, mode);
}

/* Flight Deck fork: the socket file this daemon bound, by identity. A path is only a name: once
 * this daemon's socket file is gone (unlinked by someone else) a NEW daemon can bind the same
 * path, and unlinking by name at exit would then delete the new daemon's socket. See
 * server_atexit_handler(). */
static bool server_sock_bound;
static dev_t server_sock_dev;
static ino_t server_sock_ino;

static int server_create_socket(const char *name) {
	if (!set_socket_name(&sockaddr, name))
		return -1;
	int fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd == -1)
		return -1;
	socklen_t socklen = offsetof(struct sockaddr_un, sun_path) + strlen(sockaddr.sun_path) + 1;
	mode_t mask = umask(S_IXUSR|S_IRWXG|S_IRWXO);
	int r = bind(fd, (struct sockaddr*)&sockaddr, socklen);
	umask(mask);

	if (r == -1) {
		close(fd);
		return -1;
	}

	if (listen(fd, 5) == -1) {
		unlink(sockaddr.sun_path);
		close(fd);
		return -1;
	}

	struct stat st;
	if (stat(sockaddr.sun_path, &st) == 0) {
		server_sock_bound = true;
		server_sock_dev = st.st_dev;
		server_sock_ino = st.st_ino;
	}
	return fd;
}

static int server_set_socket_non_blocking(int sock) {
	int flags;
	if ((flags = fcntl(sock, F_GETFL, 0)) == -1)
		flags = 0;
    	return fcntl(sock, F_SETFL, flags | O_NONBLOCK);
}

static Client *server_accept_client(void) {
	int newfd = accept(server.socket, NULL, NULL);
	if (newfd == -1 || server_set_socket_non_blocking(newfd) == -1)
		goto error;
	Client *c = client_malloc(newfd);
	if (!c)
		goto error;
	/* Flight Deck fork (send queue): a write no larger than this mark is
	 * all-or-nothing, which keeps every packet whole on the wire -- see
	 * queue_flush() in abduco.c. macOS's default (2048) already covers a packet;
	 * this pins it. Best effort: a refusal leaves that default in place. */
	int lowat = (int)sizeof(Packet);
	setsockopt(newfd, SOL_SOCKET, SO_SNDLOWAT, &lowat, sizeof lowat);
	if (!server.clients)
		server_mark_socket_exec(true, true);
	c->socket = newfd;
	c->state = STATE_CONNECTED;
	c->next = server.clients;
	server.clients = c;
	server.read_pty = true;
	return c;
error:
	if (newfd != -1)
		close(newfd);
	return NULL;
}

static bool server_read_pty(Packet *pkt) {
	pkt->type = MSG_CONTENT;
	ssize_t len = read(server.pty, pkt->u.msg, sizeof(pkt->u.msg));
	if (len > 0)
		pkt->len = len;
	else if (len == 0)
		server.running = false;
	else if (len == -1 && errno != EAGAIN && errno != EINTR && errno != EWOULDBLOCK)
		server.running = false;
	print_packet("server-read-pty:", pkt);
	return len > 0;
}

/* Flight Deck fork (send queue): client input waiting for the pty past this
 * stops the daemon reading client sockets, so a child that never reads its
 * input cannot grow the queue without bound; each client then holds its own
 * input. Keystrokes and pastes are small; a megabyte means the child has not
 * read for a long time. */
#define SERVER_PTY_INPUT_MAX ((size_t)1 << 20)

/* Flight Deck fork (send queue): writes what the pty takes now, never waiting.
 * A write error other than EAGAIN means the child's side is gone, which is
 * what upstream's failed write_all() concluded too. */
static void server_flush_pty(void) {
	while (bq_backlog(&server.pty_in) > 0) {
		ssize_t n = write(server.pty, server.pty_in.data + server.pty_in.off,
		                  bq_backlog(&server.pty_in));
		if (n > 0) {
			bq_consume(&server.pty_in, (size_t)n);
			continue;
		}
		if (n == -1 && errno == EINTR)
			continue;
		if (n == -1 && (errno == EAGAIN || errno == EWOULDBLOCK))
			return;
		debug("server-flush-pty: FAILED\n");
		server.running = false;
		return;
	}
}

/* Flight Deck fork (send queue): queues client input for the pty and writes
 * what it takes now; the main loop writes the rest when the pty is writable.
 *
 * Upstream wrote with write_all() to a blocking pty master. A child like claude
 * reads its input only between its own tty writes, so a child blocked writing
 * output reads nothing, and once its input queue was full (2 KiB of input did
 * it, measured) the daemon sat in write() for good: the one thing that could unblock the child, reading the
 * pty, was the thing the daemon could no longer do. With the client send queue
 * that state became reachable whenever a client fell past
 * server_backlog_limit(), and it outlived the client that caused it (found in
 * review, 2026-11-14; Tests/fd-abduco/run_backlog_recovery_test.sh). Packets
 * arriving apart are still written apart while the pty keeps up, so a paste and
 * a Return two seconds later still reach the child as two reads. */
static bool server_write_pty(Packet *pkt) {
	print_packet("server-write-pty:", pkt);
	if (!server.running)
		return false;
	bool idle = bq_backlog(&server.pty_in) == 0;
	if (!bq_append(&server.pty_in, pkt->u.msg, pkt->len)) {
		debug("server-write-pty: out of memory, input dropped\n");
		return false;
	}
	if (idle)
		server_flush_pty();
	return server.running;
}

static bool server_recv_packet(Client *c, Packet *pkt) {
	if (recv_packet(c->socket, pkt)) {
		print_packet("server-recv:", pkt);
		return true;
	}
	debug("server-recv: FAILED\n");
	c->state = STATE_DISCONNECTED;
	return false;
}

/* Flight Deck fork (send queue): how far behind one client may fall before the
 * daemon stops reading the pty, so a client that never reads again cannot grow
 * its queue without bound. Room for a whole replay (the ring plus its packet
 * headers, 16 bytes per 1024) and then 16 MiB of live output. Stopping the pty
 * is upstream's behaviour, so past this limit nothing is worse than before; but
 * the child is not slowed down by a client that is merely draining a replay,
 * and client input is still forwarded either way. */
static size_t server_backlog_limit(void) {
	return server.outlog.budget + server.outlog.budget / 16 + ((size_t)16 << 20);
}

/* Flight Deck fork (send queue): sends what `c`'s socket takes now (see
 * queue_flush() in abduco.c). False only when the client is gone, which marks
 * it STATE_DISCONNECTED; the rest of a backlog waits for the main loop's next
 * writable select(). */
static bool server_flush_client(Client *c) {
	if (queue_flush(c, c->socket))
		return true;
	debug("server-flush: FAILED\n");
	c->state = STATE_DISCONNECTED;
	return false;
}

/* Flight Deck fork (send queue): queues `pkt` for `c` and sends what the socket
 * takes now. Upstream wrote with write_all(), which spins on EAGAIN until the
 * last byte is out, so one slow client stopped the whole daemon: no client
 * input reached the pty and the pty was not read. An attach replay is up to
 * 4 MiB, and a release swap re-attaches every tab at once, so that stop lasted
 * minutes. A phone prompt typed in that window (Ctrl+U, paste, then Return two
 * seconds later) reached claude as one chunk when the replay ended, and claude
 * folded the Return into the text, so nothing was submitted (2026-11-14). And
 * when the client was itself blocked sending to the daemon, neither side read
 * again: both spun at full CPU until the tab was torn down.
 *
 * Only an idle queue is written to here. A queue with a backlog means the
 * socket was full a moment ago, so this packet waits behind it for the main
 * loop's writable select() rather than costing an EAGAIN per packet -- a
 * replay queues thousands at once. */
static bool server_send_packet(Client *c, Packet *pkt) {
	print_packet("server-send:", pkt);
	if (c->state == STATE_DISCONNECTED)
		return false;
	bool idle = queue_backlog(c) == 0;
	if (queue_packet(c, pkt) && (!idle || server_flush_client(c)))
		return true;
	debug("FAILED\n");
	c->state = STATE_DISCONNECTED;
	return false;
}

/* Flight Deck fork (mode preamble): send `len` bytes of `buf` to client `c`
 * as one or more MSG_CONTENT packets, chunked to fit Packet.u.msg. Used both
 * for the synthesized mode-preamble and (Flight Deck fork, DRY) the
 * pre-existing outlog history replay right after it, which used to open-code
 * this identical chunking loop. Bails out on the first failed send rather
 * than continuing to write chunks to what server_send_packet() has already
 * marked STATE_DISCONNECTED. */
static void server_send_content(Client *c, const char *buf, size_t len) {
	/* Flight Deck fork (send queue): room for every packet at once. */
	size_t body = sizeof(((Packet *)0)->u.msg);
	bq_reserve(&c->out, len + (len + body - 1) / body * packet_header_size());
	for (size_t off = 0; off < len; ) {
		Packet rp;
		memset(&rp, 0, sizeof rp);
		size_t chunk = len - off;
		if (chunk > sizeof(rp.u.msg))
			chunk = sizeof(rp.u.msg);
		rp.type = MSG_CONTENT;
		rp.len = chunk;
		memcpy(rp.u.msg, buf + off, chunk);
		if (!server_send_packet(c, &rp))
			return;
		off += chunk;
	}
}

static void server_pty_died_handler(int sig) {
	int errsv = errno;
	pid_t pid;

	while ((pid = waitpid(-1, &server.exit_status, WNOHANG)) != 0) {
		if (pid == -1)
			break;
		server.exit_status = WEXITSTATUS(server.exit_status);
		server_mark_socket_exec(true, false);
	}

	debug("server pty died: %d\n", server.exit_status);
	errno = errsv;
}

static void server_sigterm_handler(int sig) {
	exit(EXIT_FAILURE); /* invoke atexit handler */
}

static void server_sigusr1_handler(int sig) {
	int socket = server_create_socket(server.session_name);
	if (socket != -1) {
		if (server.socket)
			close(server.socket);
		server.socket = socket;
	}
}

/* Flight Deck fork (Task 1): "<socket>.pid" sidecar holding the server
 * process's own decimal pid, so Flight Deck can SIGTERM the daemon that
 * owns the PTY without first attaching to it. Reuses the already-resolved
 * `sockaddr.sun_path` (set once, before forking, by server_create_socket())
 * rather than tracking a second static -- both the write here and the
 * unlink in server_atexit_handler() derive the same path from it. A write
 * failure is non-fatal: the daemon still runs, it just can't be signalled
 * by pidfile. */
static bool server_pidfile_path(char *path, size_t size) {
	int n = snprintf(path, size, "%s.pid", sockaddr.sun_path);
	return n >= 0 && (size_t)n < size;
}

static bool server_write_pidfile(void) {
	char path[sizeof(sockaddr.sun_path) + 4];
	if (!server_pidfile_path(path, sizeof(path)))
		return false;
	int fd = open(path, O_WRONLY|O_CREAT|O_TRUNC, S_IRUSR|S_IWUSR);
	if (fd == -1)
		return false;
	char buf[32];
	int len = snprintf(buf, sizeof(buf), "%d\n", (int)getpid());
	bool ok = len > 0 && (size_t)len < sizeof(buf) && write_all(fd, buf, len) == len;
	close(fd);
	return ok;
}

/* Flight Deck fork: removes the pidfile only while it still names this process. A daemon whose
 * path was taken over (see server_sock_bound) must not delete its successor's pidfile, which
 * Flight Deck reads to find the live daemon. */
static void server_remove_pidfile(void) {
	char path[sizeof(sockaddr.sun_path) + 4];
	if (!server_pidfile_path(path, sizeof(path)))
		return;
	FILE *f = fopen(path, "r");
	if (!f)
		return;
	long pid = 0;
	int n = fscanf(f, "%ld", &pid);
	fclose(f);
	if (n == 1 && pid == (long)getpid())
		unlink(path);
}

/* Flight Deck fork: unlinks the socket only if the path still IS the file this daemon bound.
 * 2026-10-15: an orphaned daemon whose path had been reused exited and unlinked it by name,
 * deleting the live daemon's socket; Flight Deck's next launch read the tab as dead and resumed
 * its conversation a second time. */
static void server_atexit_handler(void) {
	struct stat st;
	if (server_sock_bound && stat(sockaddr.sun_path, &st) == 0 &&
	    st.st_dev == server_sock_dev && st.st_ino == server_sock_ino)
		unlink(sockaddr.sun_path);
	server_remove_pidfile();
}

static void server_mainloop(void) {
	atexit(server_atexit_handler);
	fd_set new_readfds, new_writefds;
	FD_ZERO(&new_readfds);
	FD_ZERO(&new_writefds);
	FD_SET(server.socket, &new_readfds);
	int new_fdmax = server.socket;
	bool exit_packet_delivered = false;
	/* Flight Deck fork (send queue): input is written as the pty takes it
	 * (server_write_pty()). Reads already treat EAGAIN as "nothing yet". */
	server_set_socket_non_blocking(server.pty);

	if (server.read_pty)
		FD_SET_MAX(server.pty, &new_readfds, new_fdmax);

	while (server.clients || !exit_packet_delivered) {
		int fdmax = new_fdmax;
		fd_set readfds = new_readfds;
		fd_set writefds = new_writefds;
		FD_SET_MAX(server.socket, &readfds, fdmax);

		if (select(fdmax+1, &readfds, &writefds, NULL, NULL) == -1) {
			if (errno == EINTR)
				continue;
			die("server-mainloop");
		}

		FD_ZERO(&new_readfds);
		FD_ZERO(&new_writefds);
		new_fdmax = server.socket;

		bool pty_data = false;

		Packet server_packet, client_packet;

		if (FD_ISSET(server.socket, &readfds))
			server_accept_client();

		if (FD_ISSET(server.pty, &readfds)) {
			pty_data = server_read_pty(&server_packet);
			/* Flight Deck fork (Task 3): capture what was just read, before it is
			 * forwarded to clients below, so replay can hand it to late attachers. */
			if (pty_data)
				fd_outlog_append(&server.outlog, server_packet.u.msg, server_packet.len);
		}

		/* Flight Deck fork (send queue): set when some client's queue is past
		 * server_backlog_limit(), which stops the pty being read below. */
		bool backlogged = false;

		/* Flight Deck fork (send queue): the pty takes what it can, and
		 * client input is read only while what it has not taken is under
		 * SERVER_PTY_INPUT_MAX. Once the child has exited, client sockets
		 * are always read: the MSG_EXIT echo has to get through. */
		if (FD_ISSET(server.pty, &writefds))
			server_flush_pty();
		bool take_input = !server.running || bq_backlog(&server.pty_in) < SERVER_PTY_INPUT_MAX;

		for (Client **prev_next = &server.clients, *c = server.clients; c;) {
			/* Flight Deck fork (send queue): first, whatever this client's
			 * socket will now take. Then its input is read below whether or
			 * not its queue has emptied: reading input is exactly what the
			 * upstream daemon stopped doing while it waited on a slow client. */
			if (FD_ISSET(c->socket, &writefds))
				server_flush_client(c);
			if (c->state != STATE_DISCONNECTED && take_input &&
			    FD_ISSET(c->socket, &readfds) && server_recv_packet(c, &client_packet)) {
				switch (client_packet.type) {
				case MSG_CONTENT:
					server_write_pty(&client_packet);
					break;
				case MSG_ATTACH:
					c->flags = client_packet.u.i;
					if (c->flags & CLIENT_LOWPRIORITY)
						server_sink_client();
					break;
				case MSG_RESIZE:
					/* Flight Deck fork (Task 3): this is the point a client actually
					 * becomes attached -- MSG_ATTACH above only records flags; the
					 * client always follows it with MSG_RESIZE (client.c:
					 * client.need_resize starts true). Replay history to this client
					 * only, once, on the CONNECTED/DETACHED -> ATTACHED transition,
					 * and do it before falling through to the live-forwarding code
					 * below so history always precedes any live/resize repaint. A
					 * later client-initiated resize also sends MSG_RESIZE while
					 * already ATTACHED; that must not replay again. */
					if (c->state != STATE_ATTACHED) {
						c->state = STATE_ATTACHED;
						fd_outlog_trim(&server.outlog);
						/* Flight Deck fork (mode preamble): unconditionally
						 * re-assert every tracked DEC private mode's current
						 * value before the history replay below. Idempotent --
						 * if the mode's own set/reset bytes are still inside
						 * the replay window, re-asserting it here is a
						 * harmless duplicate; once they've aged out of the
						 * trimmed ring, this is what restores the mode on a
						 * brand-new terminal surface. See fd_outlog_preamble()
						 * in fd_outlog.c. */
						size_t preamble_len = fd_outlog_preamble_size(&server.outlog);
						if (preamble_len > 0) {
							char *preamble = malloc(preamble_len);
							if (preamble) {
								fd_outlog_preamble(&server.outlog, preamble);
								server_send_content(c, preamble, preamble_len);
								free(preamble);
							}
						}
						server_send_content(c, server.outlog.data, server.outlog.len);
					} else {
						c->state = STATE_ATTACHED;
					}
				case MSG_REDRAW:
					if (!(c->flags & CLIENT_READONLY) && (client_packet.type == MSG_REDRAW || c == server.clients)) {
						debug("server-ioct: TIOCSWINSZ\n");
						ioctl(server.pty, TIOCSWINSZ, &client_packet.u.ws);
					}
					kill(-server.pid, SIGWINCH);
					break;
				case MSG_EXIT:
					exit_packet_delivered = true;
					/* fall through */
				case MSG_DETACH:
					c->state = STATE_DISCONNECTED;
					break;
				default: /* ignore package */
					break;
				}
			}

			if (c->state == STATE_DISCONNECTED) {
				bool first = (c == server.clients);
				Client *t = c->next;
				client_free(c);
				*prev_next = c = t;
				if (first && server.clients) {
					Packet pkt = {
						.type = MSG_RESIZE,
						.len = 0,
					};
					server_send_packet(server.clients, &pkt);
				} else if (!server.clients) {
					server_mark_socket_exec(false, true);
				}
				continue;
			}

			if (take_input)
				FD_SET_MAX(c->socket, &new_readfds, new_fdmax);

			/* Flight Deck fork (Task 3 fix): a client is STATE_CONNECTED from
			 * accept() until its MSG_RESIZE lands (a separate select() iteration
			 * from its MSG_ATTACH) -- during that gap it must not receive live PTY
			 * output, or those same bytes (already captured into server.outlog)
			 * arrive twice: once here, live, and again moments later as the head
			 * of the MSG_RESIZE replay. Gate on STATE_ATTACHED so live forwarding
			 * only ever reaches a client whose replay has already been sent. */
			if (pty_data && c->state == STATE_ATTACHED)
				server_send_packet(c, &server_packet);
			if (!server.running) {
				if (server.exit_status != -1) {
					/* Flight Deck fork (send queue): once per client. Upstream
					 * sent it again on every pass, harmless while each send
					 * blocked until written; queued, every pass would add
					 * another copy behind a client that is not reading. */
					if (!c->exit_queued) {
						Packet pkt = {
							.type = MSG_EXIT,
							.u.i = server.exit_status,
							.len = sizeof(pkt.u.i),
						};
						if (server_send_packet(c, &pkt))
							c->exit_queued = true;
						else
							FD_SET_MAX(c->socket, &new_writefds, new_fdmax);
					}
				} else {
					FD_SET_MAX(c->socket, &new_writefds, new_fdmax);
				}
			}
			/* Flight Deck fork (send queue): a backlog waits for the socket to
			 * take more, and a large one stops the pty being read. */
			if (queue_backlog(c) > 0)
				FD_SET_MAX(c->socket, &new_writefds, new_fdmax);
			if (queue_backlog(c) > server_backlog_limit())
				backlogged = true;
			prev_next = &c->next;
			c = c->next;
		}

		if (server.running && server.read_pty && !backlogged)
			FD_SET_MAX(server.pty, &new_readfds, new_fdmax);
		if (server.running && bq_backlog(&server.pty_in) > 0)
			FD_SET_MAX(server.pty, &new_writefds, new_fdmax);
	}

	exit(EXIT_SUCCESS);
}
