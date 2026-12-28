<?php
declare(strict_types=1);

namespace App\Books;

/** A group in the chart of accounts, with everything below it added up. */
final class AccountGroup
{
    /** @var list<AccountGroup> */
    public array $groups = [];

    /** @var list<AccountLedger> */
    public array $ledgers = [];

    public Balance $opening;
    public Balance $closing;
    public string $debits = '0';
    public string $credits = '0';

    public function __construct(public readonly ?int $id, public readonly ?string $code, public readonly ?string $name)
    {
        $this->opening = new Balance();
        $this->closing = new Balance();
    }

    public string $title { get => OpenBooks::codeAndName($this->code, $this->name); }

    /** The top, that holds the main groups and is not a group itself. */
    public bool $isTop { get => $this->id === null; }

    /** Assets, Liabilities, Incomes and Expenses can be neither changed nor deleted. */
    public bool $isMain { get => $this->id !== null && $this->id <= 4; }

    public function include(self|AccountLedger $part, Money $money): void
    {
        $this->opening = $this->opening->plus($part->opening, $money);
        $this->closing = $this->closing->plus($part->closing, $money);
        $this->debits = $money->add($this->debits, $part->debits);
        $this->credits = $money->add($this->credits, $part->credits);
        if ($part instanceof self) {
            $this->groups[] = $part;
        } else {
            $this->ledgers[] = $part;
        }
    }
}
