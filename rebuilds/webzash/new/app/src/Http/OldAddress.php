<?php
declare(strict_types=1);

namespace App\Http;

/**
 * Addresses that name the starting file, such as /index.php and /index.php/accounts/show. They worked
 * without rewriting on the old server, so they are in bookmarks; the pages behind them are the same.
 */
final class OldAddress
{
    /**
     * The server's variables as if the plain address had been asked for.
     *
     * @param array<string, mixed> $server
     * @return array<string, mixed>
     */
    public static function plain(array $server): array
    {
        [$path, $query] = explode('?', (string)($server['REQUEST_URI'] ?? ''), 2) + [1 => null];
        $script = (string)($server['SCRIPT_NAME'] ?? '/index.php');
        $folder = rtrim(dirname($script), '/');
        $plain = self::path(substr($path, strlen($folder)));
        if (!str_starts_with($path, $folder . '/') || $plain === null) {
            return $server;
        }
        unset($server['PATH_INFO'], $server['ORIG_PATH_INFO']);

        return ['REQUEST_URI' => $folder . $plain . ($query === null ? '' : "?$query"), 'PHP_SELF' => $script] + $server;
    }

    /** The address behind the file's name; null when $path does not name it. */
    private static function path(string $path): ?string
    {
        if (preg_match('~^(?:/+app/+webroot)?/+index\.php(/.*)$~s', $path, $found)) {
            return $found[1];
        }
        if ($path === '/index.php') {
            return '/';
        }

        // Old behaviour kept: whatever stands before it, this end means the first page.
        return str_ends_with($path, '/webroot/index.php') ? '/' : null;
    }
}
