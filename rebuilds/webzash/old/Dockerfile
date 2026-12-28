# The old program: Webzash 3.0 on CakePHP 2.10.24 and PHP 7.4, unmodified.
# Build contexts are named so the sources stay outside this repository (see lab.sh).
FROM php:7.4-apache
COPY --from=clock labclock.c /tmp/
RUN gcc -shared -fPIC -O2 -o /usr/local/lib/labclock.so /tmp/labclock.c \
 && docker-php-ext-install -j4 bcmath pdo_mysql > /dev/null && a2enmod -q rewrite
COPY --from=cakephp . /var/www/html/
COPY --from=boostcake . /var/www/html/app/Plugin/BoostCake/
COPY --from=webzash . /var/www/html/app/Plugin/Webzash/
COPY setup.sh core-lab.php webzash.php sendmail-sink /tmp/
RUN sh /tmp/setup.sh
COPY entry.sh /entry.sh
CMD ["sh", "/entry.sh"]
