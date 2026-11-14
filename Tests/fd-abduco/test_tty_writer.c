/* Tests/fd-abduco/test_tty_writer.c — a session child shaped like claude's
 * event loop: it writes output with blocking writes and reads stdin only
 * between them, so while a tty write blocks it reads nothing. Raw mode; every
 * byte of input is appended to the file named by $MARK. */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>
#include <sys/select.h>

int main(void) {
	struct termios t;
	if (tcgetattr(0, &t) == 0) {
		cfmakeraw(&t);
		tcsetattr(0, TCSANOW, &t);
	}
	const char *path = getenv("MARK");
	int mark = open(path, O_WRONLY | O_CREAT | O_APPEND, 0600);
	if (mark < 0)
		return 1;
	char out[512], in[65536];
	memset(out, 'Y', sizeof out);
	for (;;) {
		if (write(1, out, sizeof out) < 0)
			return 0;
		for (;;) {
			fd_set r;
			FD_ZERO(&r);
			FD_SET(0, &r);
			struct timeval zero = { 0, 0 };
			if (select(1, &r, NULL, NULL, &zero) <= 0)
				break;
			ssize_t n = read(0, in, sizeof in);
			if (n <= 0)
				return 0;
			write(mark, in, (size_t)n);
		}
	}
}
