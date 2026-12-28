#!/usr/bin/env bash
# build.sh [old|new|all] — builds dist/, a folder of static files that runs the old program and
# its rebuild inside a browser: PHP as WebAssembly, SQLite for MySQL, no server.
#   ./build.sh          both (the new one only if NEW has a program in it)
#   GZ=1 ./build.sh     the big files gzipped inside, for a host that does not compress
#   SRC=/home/user      where the pinned sources of the old program are
#   NEW=$SRC/rebuild/webzash-next   the rebuild
# The sources are only read. All changes are made to the copies under .work/.
# Licences: PHP.wasm GPL-2.0-or-later, PHP PHP-3.01, CakePHP and Webzash MIT.
set -euo pipefail
cd "$(dirname "$0")"
what=${1:-all}; SRC=${SRC:-/home/user}; NEW=${NEW:-$SRC/rebuild/webzash-next}
[ -d node_modules/esbuild ] || npm install --no-audit --no-fund --no-package-lock --loglevel=error
mkdir -p dist .work/db
php php/seed.php ../seed/seed.sql .work/db

copy() { # from to tar-exclusions...: a copy without the parts named
  local from=$1 to=$2; shift 2
  mkdir -p "$to"; tar c -C "$from" --exclude=.git --exclude=.htaccess --exclude=empty "$@" . | tar x -C "$to"
}

engine() { # name php-version: the worker and the PHP engine
  local u=${2/./_} d=node_modules/@php-wasm/web-${2/./-}/asyncify
  install -m 644 "$d"/*/"php_$u.wasm" "dist/php-$1.wasm"
  npx esbuild "src/worker-$1.js" --bundle --format=iife --platform=browser --charset=utf8 --legal-comments=inline \
    --alias:php-loader="./$d/php_$u.js" --define:import.meta.url='"http://app.local/"' --loader:.wasm=empty \
    --external:fs --external:path --external:url --external:module --external:crypto --external:tls --external:net --external:ws --external:events --external:worker_threads --external:child_process --external:os --external:util --external:http --external:stream --log-level=error --outfile="dist/worker-$1.js"
}

old() {
  rm -rf .work/old
  local s=.work/old a=.work/old/www/app
  copy "$SRC/cakephp/cakephp-2.10.24/app" $a --exclude=./Test --exclude=./Console --exclude=./tmp --exclude=./webroot/test.php --exclude=./webroot/files
  copy "$SRC/cakephp/cakephp-2.10.24/lib" $s/www/lib --exclude=./Cake/Test --exclude=./Cake/Console
  copy "$SRC/slywalker/boost_cake" $a/Plugin/BoostCake --exclude=./Test
  copy "$SRC/prashants/webzash" $a/Plugin/Webzash --exclude=./Config/Migrate
  # As ../old/setup.sh configures it.
  sed -i "s/Configure::write('debug', 2)/Configure::write('debug', 0)/
    s/^\(\s*Configure::write('Security.salt', '\)[^']*/\1lab-salt-3f9a7c1e5b2d8046lab-salt-3f9a7c/
    s/^\(\s*Configure::write('Security.cipherSeed', '\)[^']*/\1768593096574535424967496836/
    s,^\s*//date_default_timezone_set('UTC');,date_default_timezone_set('UTC');," $a/Config/core.php
  printf "\nCakePlugin::load('BoostCake');\nCakePlugin::load('Webzash', array('routes' => true, 'bootstrap' => true));\n" >> $a/Config/bootstrap.php
  sed -i '/^\s*Router::connect/s|^|//|' $a/Config/routes.php
  cp ../old/core-lab.php $a/Config/database.php; cp ../old/webzash.php $a/Config/webzash.php
  # What differs in the browser: SQLite behind the name Mysql, and mail kept instead of sent.
  mkdir -p $a/Model/Datasource/Database $a/Lib/Network/Email $s/www/demo $s/data $a/tmp/{logs,sessions,tests} $a/tmp/cache/{models,persistent,views}
  cp php/old-Mysql.php $a/Model/Datasource/Database/Mysql.php
  cp php/old-SmtpTransport.php $a/Lib/Network/Email/SmtpTransport.php
  cp php/mysql-to-sqlite.php $s/www/demo/
  cp -r .work/db $s/data/db
  engine old 7.4
  node tools/pack.mjs $s dist/program-old.json '{"label":"Webzash 3.0, 2014","docroot":"/www/app/webroot","statics":[["/webzash/","/www/app/Plugin/Webzash/webroot/"],["/","/www/app/webroot/"]],"ini":{"memory_limit":"256M","display_errors":"0","log_errors":"1","date.timezone":"UTC","session.save_path":"/data/sess"}}'
}

[ -f src/build-new.sh ] && . src/build-new.sh
case $what in
  old) old ;;
  new) new ;;
  all) old; if declare -F new > /dev/null && [ -f "$NEW/composer.lock" ]; then new; fi ;;
  *) sed -n 2,9p "$0"; exit 2 ;;
esac
cp src/demo.js index.html dist/
node tools/index.mjs
