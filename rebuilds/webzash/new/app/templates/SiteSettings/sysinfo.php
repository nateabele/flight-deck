<?php

use Cake\Core\Configure;

$bigNumbers = extension_loaded('bcmath');
?>
<div class="panel">
    <div>Application version : <?= h(Configure::read('Webzash.version')) ?></div>
    <div>Application database version : <?= h(Configure::read('Webzash.databaseVersion')) ?></div>
    <div>PHP version : <?= h(PHP_VERSION) ?></div>
    <div<?= $bigNumbers ? '' : ' class="wrong-value"' ?>>PHP BC Math library : <?= $bigNumbers ? 'Yes' : 'No' ?></div>
<?php if (class_exists(SQLite3::class)): ?>
    <div>PHP Sqlite3 library : <?= h(SQLite3::version()['versionString']) ?></div>
<?php endif ?>
    <div>CakePHP version : <?= h(Configure::version()) ?></div>
</div>
