<?php
declare(strict_types=1);

namespace App\Books;

use InvalidArgumentException;

/**
 * Amounts: exact decimal arithmetic at the number of places the books use, and how an amount is
 * written. Amounts travel as strings ('1250.00') with a side, 'D' (debit) or 'C' (credit).
 */
final class Money
{
    public const array FORMATS = ['none', '##,###.##', '##,##.##', '###,###.##'];

    public function __construct(public readonly int $places = 2, public readonly string $format = 'none')
    {
    }

    /** The same books with amounts written plain, as the spreadsheet downloads need them. */
    public function plain(): self
    {
        return new self($this->places, 'none');
    }

    public function add(mixed $a, mixed $b): string
    {
        return bcadd(self::number($a), self::number($b), $this->places);
    }

    public function subtract(mixed $a, mixed $b): string
    {
        return bcsub(self::number($a), self::number($b), $this->places);
    }

    public function negate(mixed $a): string
    {
        return bcmul(self::number($a), '-1', $this->places);
    }

    /** -1, 0 or 1, looking only at the places the books use. */
    public function compare(mixed $a, mixed $b): int
    {
        return bccomp(self::number($a), self::number($b), $this->places);
    }

    public function isZero(mixed $a): bool
    {
        return $this->compare($a, 0) === 0;
    }

    /**
     * Adds two amounts that each have a side.
     *
     * @return array{amount: string, dc: string}
     */
    public function addSided(mixed $a, string $aSide, mixed $b, string $bSide): array
    {
        if ($aSide === $bSide && ($aSide === 'D' || $aSide === 'C')) {
            return ['amount' => $this->add($a, $b), 'dc' => $aSide];
        }
        if ($this->compare($a, $b) > 0) {
            return ['amount' => $this->subtract($a, $b), 'dc' => $aSide];
        }

        return ['amount' => $this->subtract($b, $a), 'dc' => $bSide];
    }

    /**
     * An amount for reading. Side 'D' or 'C' writes "Dr 5.00" or "Cr 5.00" and a negative amount
     * on the other side; 'X' writes a positive amount as Dr and a negative one as Cr; any other
     * side writes the number alone.
     */
    public function show(?string $side, mixed $amount): string
    {
        if ($this->isZero($amount)) {
            return $this->group($this->fixed(0));
        }
        $positive = $this->compare($amount, 0) > 0;
        $size = $positive ? $amount : $this->negate($amount);

        return match ($side) {
            'D', 'X' => ($positive ? 'Dr ' : 'Cr ') . $this->group($this->fixed($size)),
            'C' => ($positive ? 'Cr ' : 'Dr ') . $this->group($this->fixed($size)),
            default => $this->group($this->fixed($amount)),
        };
    }

    /** Writes the thousands separators the way the books' currency format asks. */
    public function group(string $number): string
    {
        return match ($this->format) {
            'none' => $number,
            '##,###.##' => $this->commas($number, 3),
            '##,##.##' => $this->commas($number, 2),
            '###,###.##' => (string)preg_replace('/\B(?=(\d{3})+(?!\d)(?=\.))/', ',', $this->fixed($number)),
            default => throw new InvalidArgumentException('Invalid currency format selected.'),
        };
    }

    /** How many digits follow the point, as typed. */
    public static function typedPlaces(string $amount): int
    {
        $tail = strrchr($amount, '.');

        return $tail === false ? 0 : strlen($tail) - 1;
    }

    private function fixed(mixed $amount): string
    {
        $number = is_float($amount) ? $amount : (float)self::number($amount);

        // Old behaviour kept: from about ten trillion on, the last digit is a cent off now and then
        // (bugs-found.json: huge-amounts-a-cent-off).
        return abs($number) * 10 ** $this->places >= 1e15
            ? sprintf("%.{$this->places}F", $number)
            : number_format($number, $this->places, '.', '');
    }

    /** Commas after the last $last digits, then after every two. */
    private function commas(string $number, int $last): string
    {
        [$whole, $part] = explode('.', $number, 2) + [1 => null];
        $part = $part === null ? ($this->places === 2 ? '00' : '000') : substr($part, 0, $this->places);
        if (strlen($whole) > $last) {
            $head = substr($whole, 0, -$last);
            $groups = [];
            while (strlen($head) > 2) {
                array_unshift($groups, substr($head, -2));
                $head = substr($head, 0, -2);
            }
            array_unshift($groups, $head);
            $whole = implode(',', $groups) . ',' . substr($whole, -$last);
        }
        if (str_starts_with($whole, '-,')) {
            $whole = '-' . substr($whole, 2);
        }

        return $whole . '.' . $part;
    }

    /** What is not a plain decimal number counts as zero. */
    public static function number(mixed $value): string
    {
        $text = (string)$value;

        return preg_match('/^[+-]?(\d+(\.\d*)?|\.\d+)$/D', $text) === 1 ? rtrim($text, '.') : '0';
    }
}
