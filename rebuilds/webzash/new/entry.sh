#!/bin/sh
# Both programs read the time from /clock/now, which the judge sets (see ../../clock/labclock.c).
export LD_PRELOAD=/usr/local/lib/labclock.so
exec apache2ctl -D FOREGROUND
