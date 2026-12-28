<?php
declare(strict_types=1);

use App\Application;
use App\Http\OldAddress;
use Cake\Http\Server;

require dirname(__DIR__) . '/config/autoload.php';

$_SERVER = OldAddress::plain($_SERVER);
$server = new Server(new Application(dirname(__DIR__) . '/config'));
$server->emit($server->run());
