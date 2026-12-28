# Sourced by build.sh: the rebuild (CakePHP 5 on PHP 8.5).
new() {
  rm -rf .work/new
  local s=.work/new a=.work/new/www/app
  # The libraries the rebuild pins, plus stand-ins for PHP's intl extension, whose engine and
  # data would add 40 MB to the download.
  mkdir -p .work/vendor/src; echo '<?php' > .work/vendor/src/functions.php
  if ! cmp -s "$NEW/composer.lock" .work/vendor/pinned.lock || [ ! -d .work/vendor/vendor/symfony ]; then
    cp "$NEW/composer.json" .work/vendor/composer.json
    if [ -f "$NEW/composer.lock" ]; then cp "$NEW/composer.lock" .work/vendor/composer.lock; fi
    ( cd .work/vendor; export COMPOSER_ALLOW_SUPERUSER=1
      composer install --no-dev --prefer-dist --ignore-platform-reqs --no-interaction --no-progress -q
      composer require symfony/polyfill-intl-icu:1.33.0 symfony/polyfill-intl-normalizer:1.33.0 --update-no-dev --prefer-dist --ignore-platform-reqs --no-interaction --no-progress -q )
    if [ -f "$NEW/composer.lock" ]; then cp "$NEW/composer.lock" .work/vendor/pinned.lock; fi
  fi
  copy "$NEW" $a --exclude=./vendor --exclude=./tests --exclude=./bin --exclude=./tmp --exclude=./logs --exclude='.php*' --exclude='*.md' --exclude='./composer.*' --exclude='./.*' --exclude='./*.sh' --exclude=./matched.txt --exclude='./*.xml'
  copy .work/vendor/vendor $a/vendor --exclude='*/tests' --exclude='*/docs' --exclude='*/bake' --exclude='*.md' --exclude='.github' --exclude='*/TestSuite' --exclude='./cakephp/cakephp/templates/bake' --exclude='./bin'
  # What differs in the browser: SQLite behind the name Mysql, and mail kept instead of sent.
  local cake=$a/vendor/cakephp/cakephp/src
  mkdir -p $s/www/demo $s/data $s/data/var/{logs,cache}
  cp php/mysql-to-sqlite.php $s/www/demo/; cp php/new-DecimalStatement.php $s/www/demo/DecimalStatement.php
  cp php/new-Mysql.php $cake/Database/Driver/Mysql.php
  local t; for t in Smtp Mail; do sed "s/class KeepMail/class ${t}Transport/" php/new-KeepMail.php > "$cake/Mailer/Transport/${t}Transport.php"; done
  cp php/new-Locale.php $a/vendor/symfony/polyfill-intl-icu/Resources/stubs/Locale.php
  cp -r .work/db $s/data/db
  engine new 8.5
  node tools/pack.mjs $s dist/program-new.json '{"label":"the rebuild","pending":'"$(php tools/pending.php $a)"',"docroot":"/www/app/webroot","statics":[["/","/www/app/webroot/"]],"env":{"WEBZASH_VAR":"/data/var"},"ini":{"memory_limit":"256M","display_errors":"0","log_errors":"1","date.timezone":"UTC","session.save_path":"/data/sess"}}'
}
