<?php
declare(strict_types=1);

require dirname(__DIR__) . '/config/paths.php';
$loader = require dirname(__DIR__) . '/config/autoload.php';
if ($loader instanceof Composer\Autoload\ClassLoader) {
    $loader->addPsr4('App\\Test\\', __DIR__);
}
