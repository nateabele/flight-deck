<?php
declare(strict_types=1);

// The libraries sit next to the code after `composer install`, or in the runtime image.
$local = dirname(__DIR__) . '/vendor/autoload.php';
$loader = require is_file($local) ? $local : '/opt/webzash/vendor/autoload.php';
$loader->setPsr4('App\\', dirname(__DIR__) . '/src');
$loader->setPsr4('App\\Test\\', dirname(__DIR__) . '/tests');

return $loader;
