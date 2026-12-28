<?php
declare(strict_types=1);

namespace App\Books;

/** Dates as the books write them (05-Apr-2026) and as the database stores them (2026-04-05). */
final class Dates
{
    public function __construct(public readonly string $format = 'd-M-Y', public readonly string $scriptFormat = 'dd-M-yy')
    {
    }

    /**
     * Attributes that give a text field a calendar (webroot/js/dates.js), here for the days from
     * $first to $last (Y-m-d). $after and $before are the ids of fields this one may not cross.
     *
     * @return array<string, ?string>
     */
    public function picker(?string $first = null, ?string $last = null, ?string $after = null, ?string $before = null): array
    {
        return ['data-date' => $this->scriptFormat, 'data-first' => $first, 'data-last' => $last, 'data-after' => $after, 'data-before' => $before, 'autocomplete' => 'off'];
    }

    /** What was typed, as Y-m-d; false when it is not a date. Nothing typed means today. */
    public static function toSql(mixed $typed): string|false
    {
        if (is_array($typed)) {
            return false;
        }
        $time = strtotime($typed . ' 00:00:00');

        return $time ? date('Y-m-d', $time) : false;
    }

    public function fromSql(?string $date): string
    {
        $time = strtotime($date . ' 00:00:00');

        return $time ? date($this->format, $time) : '';
    }

    public function fromSqlWithTime(?string $moment): string
    {
        $time = strtotime((string)$moment);

        return $time ? date($this->format . ' h:i:s A', $time) : '';
    }
}
