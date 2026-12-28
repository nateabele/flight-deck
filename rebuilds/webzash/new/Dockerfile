# The new program: PHP 8.5 + CakePHP 5. Built by ../lab.sh build-new.
# The libraries live in /opt/webzash/vendor, so a developer's checkout can be mounted over /app
# (NEW_DIR=... ../lab.sh up <n> new) without hiding them.
FROM ubuntu:26.04 AS libraries
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      apache2 libapache2-mod-php php-cli php-intl php-mbstring php-mysql php-sqlite3 php-bcmath php-xml php-curl \
      gcc libc6-dev git unzip ca-certificates > /dev/null \
 && a2enmod -q rewrite && a2dissite -q 000-default && rm -rf /var/lib/apt/lists/*
COPY --from=clock labclock.c /tmp/
RUN gcc -shared -fPIC -O2 -o /usr/local/lib/labclock.so /tmp/labclock.c

COPY --from=composer:2 /usr/bin/composer /usr/local/bin/composer
WORKDIR /opt/webzash
COPY --from=app composer.json composer.loc[k] ./
RUN mkdir -p src && echo '<?php' > src/functions.php
# Installed from git sources; the certificate bundle is only there when the build runs behind a proxy.
RUN --mount=type=secret,id=ca,required=false --mount=type=cache,target=/root/.composer \
    if [ -s /run/secrets/ca ]; then export SSL_CERT_FILE=/run/secrets/ca GIT_SSL_CAINFO=/run/secrets/ca CURL_CA_BUNDLE=/run/secrets/ca; fi; \
    COMPOSER_ALLOW_SUPERUSER=1 composer install --prefer-source --no-interaction --no-progress -q \
 && find vendor -name .git -type d -prune -exec rm -rf {} +

FROM ubuntu:26.04
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      apache2 libapache2-mod-php php-cli php-intl php-mbstring php-mysql php-sqlite3 php-bcmath php-xml php-curl ca-certificates > /dev/null \
 && a2enmod -q rewrite && a2dissite -q 000-default && rm -rf /var/lib/apt/lists/*
COPY --from=libraries /usr/local/lib/labclock.so /usr/local/lib/
COPY --from=libraries /opt/webzash /opt/webzash
COPY site.conf /etc/apache2/sites-enabled/webzash.conf
COPY php.ini /tmp/webzash.ini
RUN for d in /etc/php/*/*/conf.d; do cp /tmp/webzash.ini "$d/99-webzash.ini"; done
COPY sendmail-sink /usr/local/bin/sendmail-sink
COPY entry.sh /entry.sh
RUN chmod 755 /usr/local/bin/sendmail-sink /entry.sh && echo 'ServerName books.example' >> /etc/apache2/apache2.conf \
 && ln -sf /proc/self/fd/2 /var/log/apache2/error.log && install -d -o www-data /var/lib/webzash
COPY --from=app . /app
CMD ["/entry.sh"]
