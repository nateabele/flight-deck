<?php
declare(strict_types=1);

use Cake\Cache\Engine\FileEngine;
use App\Http\ServerLog;
use Cake\Database\Connection;
use Cake\Database\Driver\Mysql;
use Cake\Error\Renderer\WebExceptionRenderer;

$env = fn(string $name, string $default): string => getenv($name) === false ? $default : getenv($name);

// Written by the setup pages; it comes before the WEBZASH_DB_ settings. Only with WEBZASH_INSTALL=1
// are the setup pages open before it is there, so a new site is never offered to the first visitor by accident.
$masterFile = TMP . 'master.php';
$master = is_file($masterFile) ? require $masterFile : [];

return [
    'debug' => $env('WEBZASH_DEBUG', '0') === '1',
    'App' => [
        'namespace' => 'App',
        'encoding' => 'UTF-8',
        'defaultLocale' => 'en_US',
        'defaultTimezone' => 'UTC',
        'base' => false,
        'dir' => 'src',
        'webroot' => 'webroot',
        'wwwRoot' => WWW_ROOT,
        'fullBaseUrl' => false,
        'imageBaseUrl' => 'img/',
        'cssBaseUrl' => 'css/',
        'jsBaseUrl' => 'js/',
        'paths' => ['templates' => [ROOT . DS . 'templates' . DS]],
    ],
    // Also seasons the stored passwords: changing it locks everybody out.
    'Security' => ['salt' => $env('WEBZASH_SALT', 'lab-salt-3f9a7c1e5b2d8046lab-salt-3f9a7c')],
    'Webzash' => [
        'name' => 'Webzash',
        'version' => '3.0',
        'databaseVersion' => 6,
        'site' => 'http://webzash.org',
        // Whether there is a master database, the list of books and people. If not, every page leads to the setup.
        'masterReady' => $master !== [] || $env('WEBZASH_INSTALL', '0') !== '1',
        'masterFile' => $masterFile,
        // 'YES PLEASE' empties the admin password at the next visit of the login page.
        'resetAdminPassword' => '',
    ],
    'Datasources' => [
        'master' => $master + [
            'className' => Connection::class,
            'driver' => Mysql::class,
            'host' => $env('WEBZASH_DB_HOST', 'db'),
            'port' => (int)$env('WEBZASH_DB_PORT', '3306'),
            'username' => $env('WEBZASH_DB_USER', 'webzash'),
            'password' => $env('WEBZASH_DB_PASSWORD', 'webzash'),
            'database' => $env('WEBZASH_DB_NAME', 'wzmaster'),
            'prefix' => $env('WEBZASH_DB_PREFIX', ''),
            'encoding' => 'utf8',
            'persistent' => false,
            'quoteIdentifiers' => true,
            // Every value as text, as the database writes it: rows are compared with === '1'.
            'flags' => [PDO::ATTR_STRINGIFY_FETCHES => true],
            'cacheMetadata' => false,
            'log' => false,
            // Numbers too come as strings, exactly as the database writes them (RecordTable).
            'flags' => [PDO::ATTR_STRINGIFY_FETCHES => true],
        ],
        // 'books' is added on each request from the chosen account: see App\Books\BookKeeper.
    ],
    'Session' => [
        'defaults' => 'php',
        'cookie' => 'WEBZASH',
        'timeout' => 240,
        'ini' => ['session.cookie_lifetime' => 4 * 3600, 'session.cookie_httponly' => 1, 'session.cookie_samesite' => 'Lax'],
    ],
    'Error' => [
        'errorLevel' => E_ALL & ~E_USER_DEPRECATED,
        'exceptionRenderer' => WebExceptionRenderer::class,
        'skipLog' => [Cake\Http\Exception\NotFoundException::class, Cake\Routing\Exception\MissingRouteException::class, Cake\Http\Exception\MethodNotAllowedException::class],
        'log' => true,
        'trace' => true,
        'ignoredDeprecationPaths' => [],
    ],
    'Cache' => [
        'default' => ['className' => FileEngine::class, 'path' => CACHE],
        '_cake_translations_' => ['className' => FileEngine::class, 'path' => CACHE, 'prefix' => 'tr_', 'serialize' => true, 'duration' => '+1 years'],
        '_cake_model_' => ['className' => FileEngine::class, 'path' => CACHE, 'prefix' => 'model_', 'serialize' => true, 'duration' => '+1 years'],
    ],
    'Log' => ['default' => ['className' => ServerLog::class, 'levels' => ['warning', 'error', 'critical', 'alert', 'emergency']]],
    'EmailTransport' => ['default' => ['className' => 'Mail']],
    'Email' => ['default' => ['transport' => 'default', 'charset' => 'utf-8', 'headerCharset' => 'utf-8']],
];
