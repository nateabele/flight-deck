<?php
declare(strict_types=1);

namespace App\Access;

use Cake\Utility\Security;

/** Stored passwords, in the form the existing user table holds them. */
final class Password
{
    public const string TOO_SHORT = 'Password should be atleast 4 characters.';

    /** Counts bytes: two letters with accents are enough. */
    public static function isTooShort(mixed $password): bool
    {
        return !is_string($password) || strlen($password) < 4;
    }

    // Old behaviour kept: salted SHA-1, because every stored password is written that way
    // (bugs-found.json: weak-password-hash).
    public static function hash(string $password): string
    {
        return Security::hash($password, 'sha1', true);
    }

    /** A random key for the links in mails. */
    public static function key(): string
    {
        return sha1(random_bytes(20));
    }
}
