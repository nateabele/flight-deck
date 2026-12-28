<?php
declare(strict_types=1);

namespace App\Http;

use Cake\Http\ServerRequest;
use Cake\Utility\Hash;

/** Writes addresses of this program: Address::to('/entries/index', ['show' => 'receipt', 'page' => 2]). */
final class Address
{
    /**
     * @param array<string, mixed> $named name:value parts, and plain ones without a name; null is left out
     * @param array<int|string, mixed> $query
     */
    public static function to(string $page, array $named = [], array $query = []): string
    {
        foreach ($named as $name => $value) {
            if (is_array($value)) {
                foreach (Hash::flatten($value, '][') as $key => $one) {
                    $page .= '/' . $name . rawurlencode("[$key]") . ':' . rawurlencode((string)$one);
                }
            } elseif (is_int($name) ? (string)$value !== '' : $value !== null) {
                $page .= '/' . (is_int($name) ? '' : $name . ':') . rawurlencode((string)$value);
            }
        }

        return $page . ($query === [] ? '' : '?' . http_build_query($query));
    }

    /** The address of the page asked for, as links write it. */
    public static function here(ServerRequest $request): string
    {
        $query = $request->getQueryParams();

        return self::path($request) . ($query === [] ? '' : '?' . http_build_query($query));
    }

    /** The address without its query. Two slashes in a row count as one. */
    public static function path(ServerRequest $request): string
    {
        return (string)preg_replace('~/{2,}~', '/', explode('?', $request->getEnv('REQUEST_URI') ?? $request->getUri()->getPath())[0]);
    }

    /** The page of this site a link or form was on; $otherwise when the browser does not say or it was the start page. */
    public static function before(ServerRequest $request, string $otherwise): string
    {
        $from = $request->getHeaderLine('Referer');
        $site = $request->scheme() . '://' . $request->host() . '/';
        $page = str_starts_with($from, $site) ? substr($from, strlen($site)) : '';

        // Never "//", which browsers read as another site.
        return $page === '' || $page === '/' || str_starts_with($page, '//') ? $otherwise : '/' . ltrim($page, '/');
    }
}
