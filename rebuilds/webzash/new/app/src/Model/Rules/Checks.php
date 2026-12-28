<?php
declare(strict_types=1);

namespace App\Model\Rules;

use Cake\Validation\Validation;

/** The checks rules can name. Each takes the value as it was typed. */
final class Checks
{
    private const string EMAIL = '/^[\p{L}0-9!#$%&\'*+\/=?^_`{|}~-]+(?:\.[\p{L}0-9!#$%&\'*+\/=?^_`{|}~-]+)*@(?:[_\p{L}0-9][-_\p{L}0-9]*\.)*(?:[\p{L}0-9][-\p{L}0-9]{0,62})\.(?:(?:[a-z]{2}\.)?[a-z]{2,})$/ui';

    public static function notBlank(mixed $value): bool
    {
        return is_scalar($value) && preg_match('/[^\s]+/m', (string)$value) === 1;
    }

    public static function numeric(mixed $value): bool
    {
        // A trailing space counts as a number to PHP 8, but never did here.
        return is_numeric($value) && rtrim((string)$value) === (string)$value;
    }

    public static function boolean(mixed $value): bool
    {
        return in_array($value, [0, 1, '0', '1', true, false], true);
    }

    public static function maxLength(mixed $value, int $max): bool
    {
        return mb_strlen((string)$value) <= $max;
    }

    public static function minLength(mixed $value, int $min): bool
    {
        return mb_strlen((string)$value) >= $min;
    }

    public static function between(mixed $value, int $min, int $max): bool
    {
        return self::minLength($value, $min) && self::maxLength($value, $max);
    }

    /** @param list<int|string> $list */
    public static function inList(mixed $value, array $list): bool
    {
        return in_array((string)$value, array_map(strval(...), $list), true);
    }

    public static function email(mixed $value): bool
    {
        return is_scalar($value) && preg_match(self::EMAIL, (string)$value) === 1;
    }

    public static function alphaNumeric(mixed $value): bool
    {
        return is_scalar($value) && preg_match('/^[\p{Ll}\p{Lm}\p{Lo}\p{Lt}\p{Lu}\p{Nd}]+$/Du', (string)$value) === 1;
    }

    /** A calendar day written year first, with any of the usual separators. */
    public static function date(mixed $value): bool
    {
        return is_scalar($value) && Validation::date((string)$value, 'ymd');
    }

    public static function hex(mixed $value): bool
    {
        return is_string($value) && ctype_xdigit($value);
    }

    public static function side(mixed $value): bool
    {
        return $value === 'D' || $value === 'C';
    }

    /** Digits and at most $places decimals, no sign. */
    public static function amount(mixed $value, int $places): bool
    {
        return is_scalar($value) && preg_match('/^[0-9]{0,23}+(\.[0-9]{0,' . $places . '})?$/', (string)$value) === 1;
    }

    public static function notNegative(mixed $value): bool
    {
        // What is not a number counts as zero, and zero is not negative.
        return (float)(string)$value >= 0.0;
    }

    /** A day strtotime() can read, without a time of day. */
    public static function day(mixed $value): bool
    {
        return is_scalar($value) && strtotime($value . ' 00:00:00') !== false;
    }

    /** Anything strtotime() can read. */
    public static function moment(mixed $value): bool
    {
        return is_scalar($value) && strtotime((string)$value) !== false;
    }

    public static function timezone(mixed $value): bool
    {
        return in_array($value, \DateTimeZone::listIdentifiers(), true);
    }

    public static function atLeast(mixed $value, int $least): bool
    {
        return is_numeric($value) && $value >= $least;
    }

    public static function atMost(mixed $value, int $most): bool
    {
        return is_numeric($value) && $value <= $most;
    }

    /** 1, 2, 3... */
    public static function countingNumber(mixed $value): bool
    {
        return is_scalar($value) && preg_match('/^[1-9][0-9]*$/', (string)$value) === 1;
    }

    /** 0, 1, 2... */
    public static function wholeNumber(mixed $value): bool
    {
        return is_scalar($value) && preg_match('/^(?:0|[1-9][0-9]*)$/', (string)$value) === 1;
    }

    public static function ip(mixed $value): bool
    {
        return filter_var($value, FILTER_VALIDATE_IP) !== false;
    }

    public static function url(mixed $value): bool
    {
        $char = '([!"$&\'()*+,\-.@_:;=~\[\]\/0-9\p{L}\p{N}]|(%[0-9a-f]{2}))';
        $host = '(?:(?:\d{1,3}\.){3}\d{1,3}|\[[0-9a-f:.]+\]|(?:[_\p{L}0-9][-_\p{L}0-9]*\.)*(?:[\p{L}0-9][-\p{L}0-9]{0,62})\.(?:(?:[a-z]{2}\.)?[a-z]{2,}))';

        return is_scalar($value) && preg_match("/^(?:(?:https?|ftps?|sftp|file|news|gopher):\\/\\/)?$host(?::[1-9][0-9]{0,4})?(?:\\/?|\\/$char*)?(?:\\?$char*)?(?:#$char*)?\$/iu", (string)$value) === 1;
    }
}
