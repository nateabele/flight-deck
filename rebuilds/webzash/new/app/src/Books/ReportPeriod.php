<?php
declare(strict_types=1);

namespace App\Books;

/**
 * What the balance sheet and the profit and loss statement cover: the whole year, some days of it,
 * or only the opening balances. It is chosen in a form (templates/element/report_dates.php) and
 * kept in the address, /options:1/opening:0/startdate:05-Apr-2025/enddate:, so that the same
 * report can be downloaded and printed.
 */
final readonly class ReportPeriod
{
    /** Before all entries: stands for a date nobody can read, so that a wrong start takes in every entry and a wrong end none. */
    private const string NO_DAY = '0001-01-01';

    /**
     * @param bool $chosen whether somebody filled in the form
     * @param string $from as typed, '' when left open
     * @param string $until as typed, '' when left open
     * @param array<string, mixed> $given the days as the form shows them again
     */
    public function __construct(
        public bool $chosen = false,
        public bool $onlyOpening = false,
        public string $from = '',
        public string $until = '',
        private array $given = [],
    ) {
    }

    /** @param array<string, mixed> $named the name:value parts of the address */
    public static function fromAddress(array $named): self
    {
        if (empty($named['options'])) {
            return new self();
        }
        if (!empty($named['opening'])) {
            return new self(true, true);
        }

        $given = ['startdate' => $named['startdate'] ?? null, 'enddate' => $named['enddate'] ?? null];

        return new self(true, false, self::day($given['startdate']), self::day($given['enddate']), $given);
    }

    /** Where the form leads. @param array<string, mixed> $form opening, startdate and enddate */
    public static function address(string $page, array $form): string
    {
        $opening = $form['opening'] ?? null;
        if (is_scalar($opening) && (float)$opening === 1.0) {
            return "$page/options:1/opening:1";
        }
        $start = $form['startdate'] ?? null;
        $end = $form['enddate'] ?? null;
        if (empty($start) && empty($end)) {
            return $page;
        }

        return "$page/options:1/opening:0" . self::part('startdate', $start) . self::part('enddate', $end);
    }

    /** What the form shows. @return array<string, mixed> */
    public function fields(): array
    {
        return array_filter(['opening' => $this->onlyOpening ? '1' : '', ...$this->given]);
    }

    /** The first day, null for no limit. */
    public function start(): ?string
    {
        return $this->from === '' ? null : (Dates::toSql($this->from) ?: self::NO_DAY);
    }

    /** The last day, null for no limit. */
    public function end(): ?string
    {
        return $this->until === '' ? null : (Dates::toSql($this->until) ?: self::NO_DAY);
    }

    /**
     * "05-Apr-2025 to 31-Mar-2026"; null when no day was chosen.
     *
     * Old behaviour kept: a date nobody can read is written as today (bugs-found.json: report-wrong-date-as-today).
     */
    public function days(OpenBooks $books): ?string
    {
        if ($this->from === '' && $this->until === '') {
            return null;
        }
        $first = $this->from === '' ? $books->yearStart : (string)Dates::toSql($this->from);
        $last = $this->until === '' ? $books->yearEnd : (string)Dates::toSql($this->until);

        return $books->dates->fromSql($first) . ' to ' . $books->dates->fromSql($last);
    }

    /** Several days for one, which only an address written by hand has, are no day. */
    private static function day(mixed $given): string
    {
        return empty($given) ? '' : (is_array($given) ? 'Array' : (string)$given);
    }

    /** /startdate:05-Apr-2025. An empty one is written too; one that was not sent is not. */
    private static function part(string $name, mixed $value): string
    {
        if (is_array($value)) {
            return implode('', array_map(
                fn(string|int $key): string => "/$name" . rawurlencode("[$key]") . ':' . rawurlencode(is_scalar($value[$key]) ? (string)$value[$key] : ''),
                array_keys($value),
            ));
        }

        return $value === null ? '' : "/$name:" . rawurlencode((string)$value);
    }
}
