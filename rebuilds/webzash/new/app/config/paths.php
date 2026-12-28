<?php
declare(strict_types=1);

defined('DS') || define('DS', DIRECTORY_SEPARATOR);
define('ROOT', dirname(__DIR__));
define('APP_DIR', 'src');
define('APP', ROOT . DS . 'src' . DS);
define('CONFIG', ROOT . DS . 'config' . DS);
define('WWW_ROOT', ROOT . DS . 'webroot' . DS);
define('TESTS', ROOT . DS . 'tests' . DS);

// Everything written while running stays outside the code, so a checkout can be mounted read only.
define('TMP', rtrim(getenv('WEBZASH_VAR') ?: '/var/lib/webzash', '/') . DS);
define('LOGS', TMP . 'logs' . DS);
define('CACHE', TMP . 'cache' . DS);

define('CAKE_CORE_INCLUDE_PATH', dirname((new ReflectionClass(Cake\Core\App::class))->getFileName(), 3));
define('CORE_PATH', CAKE_CORE_INCLUDE_PATH . DS);
define('CAKE', CORE_PATH . 'src' . DS);
