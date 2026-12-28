<?php

/* The part of PHP's intl extension that CakePHP needs to find its English texts. */
class Locale extends Symfony\Polyfill\Intl\Icu\Locale
{
    private static string $default = 'en_US';

    public static function getDefault(): string
    {
        return self::$default;
    }

    public static function setDefault(string $locale): bool
    {
        self::$default = $locale;

        return true;
    }

    public static function parseLocale(string $locale): ?array
    {
        $parts = explode('_', str_replace('-', '_', $locale));

        return array_filter(['language' => $parts[0], 'region' => $parts[1] ?? null]);
    }
}
