# The README's install steps 3 to 6, by script.
set -e
cd /var/www/html/app
sed -i "s/Configure::write('debug', 2)/Configure::write('debug', 0)/" Config/core.php
sed -i "s/^\(\s*Configure::write('Security.salt', '\)[^']*/\1lab-salt-3f9a7c1e5b2d8046lab-salt-3f9a7c/" Config/core.php
sed -i "s/^\(\s*Configure::write('Security.cipherSeed', '\)[^']*/\1768593096574535424967496836/" Config/core.php
sed -i "s,^\s*//date_default_timezone_set('UTC');,date_default_timezone_set('UTC');," Config/core.php
grep -nE "'debug'|Security.salt|cipherSeed|timezone_set" Config/core.php
cat >> Config/bootstrap.php <<'P'
CakePlugin::load('BoostCake');
CakePlugin::load('Webzash', array('routes' => true, 'bootstrap' => true));
P
sed -i '/^\s*Router::connect/s|^|//|' Config/routes.php
cat /tmp/core-lab.php > Config/database.php
cp /tmp/webzash.php Config/webzash.php
install -m 755 /tmp/sendmail-sink /usr/local/bin/sendmail-sink
printf 'date.timezone=UTC\ndisplay_errors=Off\nlog_errors=On\nerror_log=/dev/stderr\nmemory_limit=512M\nsendmail_path=/usr/local/bin/sendmail-sink\n' > /usr/local/etc/php/conf.d/lab.ini
chown -R www-data tmp Config Plugin/Webzash/Config
