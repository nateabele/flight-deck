<?php
declare(strict_types=1);

use App\Application;
use Cake\Http\Server;

require dirname(__DIR__) . '/config/autoload.php';

// Saved links may name this file: /index.php/tags/index is /tags/index.
$_SERVER['REQUEST_URI'] = preg_replace('~^/+index\.php/*(?=[/?]|$)~', '/', $_SERVER['REQUEST_URI'] ?? '/');

$server = new Server(new Application(dirname(__DIR__) . '/config'));
$server->emit($server->run());
