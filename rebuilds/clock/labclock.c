/* labclock: LD_PRELOAD clock for the test benches. The second comes from /clock/now (a 64-bit
 * epoch the judge writes before each request), the microseconds from the real clock.
 * Not libfaketime: with its frozen clock PHP's uniqid() spins forever waiting for the next
 * microsecond, and both programs must read one shared second or every stored date is a false
 * difference. The monotonic clock is left alone; web server timeouts depend on it. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/mman.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static volatile int64_t *lab;
__attribute__((constructor)) static void open_clock(void) {
	int fd = open("/clock/now", O_RDONLY | O_CLOEXEC);
	if (fd < 0) return;
	void *p = mmap(0, 8, PROT_READ, MAP_SHARED, fd, 0);
	if (p != MAP_FAILED) lab = p;
	close(fd);
}
static int real_gettime(clockid_t id, struct timespec *ts) {
	static int (*real)(clockid_t, struct timespec *);
	if (!real) real = dlsym(RTLD_NEXT, "clock_gettime");
	return real(id, ts);
}
int clock_gettime(clockid_t id, struct timespec *ts) {
	int r = real_gettime(id, ts);
	if (!r && lab && (id == CLOCK_REALTIME || id == CLOCK_REALTIME_COARSE)) ts->tv_sec = *lab;
	return r;
}
int gettimeofday(struct timeval *restrict tv, void *restrict tz) {
	struct timespec ts;
	(void)tz;
	if (!tv) return 0;
	if (clock_gettime(CLOCK_REALTIME, &ts)) return -1;
	tv->tv_sec = ts.tv_sec; tv->tv_usec = ts.tv_nsec / 1000;
	return 0;
}
time_t time(time_t *out) {
	struct timespec ts;
	clock_gettime(CLOCK_REALTIME, &ts);
	if (out) *out = ts.tv_sec;
	return ts.tv_sec;
}
