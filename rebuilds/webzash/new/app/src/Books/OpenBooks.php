<?php
declare(strict_types=1);

namespace App\Books;

/** The books somebody is working on: the settings and entry types every page needs. */
final class OpenBooks
{
    public private(set) Money $money;
    public private(set) Dates $dates;

    /**
     * @param array<string, ?string> $settings the row of the settings table
     * @param array<int|string, array{label: string, name: string, prefix: string, suffix: string, zero_padding: string}> $entryTypes by id
     */
    public function __construct(public readonly array $settings, public readonly array $entryTypes = [])
    {
        $this->money = new Money((int)$settings['decimal_places'], (string)$settings['currency_format']);
        [$php, $script] = explode('|', (string)$settings['date_format'], 2) + [1 => ''];
        $this->dates = new Dates($php, $script);
    }

    public string $name { get => (string)$this->settings['name']; }
    public string $currency { get => (string)$this->settings['currency_symbol']; }
    public string $yearStart { get => (string)$this->settings['fy_start']; }
    public string $yearEnd { get => (string)$this->settings['fy_end']; }
    public bool $locked { get => (int)$this->settings['account_locked'] === 1; }

    /** Amounts are written plain from here on (spreadsheet downloads). */
    public function writePlainAmounts(): void
    {
        $this->money = $this->money->plain();
    }

    /** The number of an entry as people see it, such as RCP-0042/26. */
    public function entryNumber(?string $number, int|string|null $entryTypeId): string
    {
        $type = $this->entryTypes[(string)$entryTypeId] ?? ['prefix' => '', 'suffix' => '', 'zero_padding' => '0'];
        $digits = (int)$type['zero_padding'] > 0 ? str_pad((string)$number, (int)$type['zero_padding'], '0', STR_PAD_LEFT) : (string)$number;

        return $type['prefix'] . $digits . $type['suffix'];
    }

    /** "[1200] Bank", or just the name when there is no code. */
    public static function codeAndName(?string $code, ?string $name): string
    {
        return (string)$code === '' ? (string)$name : "[$code] $name";
    }
}
