<?php
declare(strict_types=1);

namespace App\Test;

/** What the old program's own functions answered, recorded by bin/record-old. */
final class OldAnswers
{
    /** @return list<list<mixed>> */
    public static function of(string $what): array
    {
        return json_decode((string)file_get_contents(__DIR__ . '/recorded/old-answers.json'), true, flags: JSON_THROW_ON_ERROR)[$what];
    }

    public static function name(mixed ...$parts): string
    {
        return json_encode($parts, JSON_THROW_ON_ERROR | JSON_UNESCAPED_UNICODE | JSON_PRESERVE_ZERO_FRACTION);
    }
}
