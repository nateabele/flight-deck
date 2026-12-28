<?php
declare(strict_types=1);

namespace App\Books;

/** An amount and its side: 'D' (debit) or 'C' (credit). */
final readonly class Balance
{
    public function __construct(public string $dc = 'D', public string $amount = '0')
    {
    }

    public function plus(self $other, Money $money): self
    {
        ['amount' => $amount, 'dc' => $dc] = $money->addSided($this->amount, $this->dc, $other->amount, $other->dc);

        return new self($dc, $amount);
    }

    /** The amount as it counts on $side: negative when it stands on the other one. */
    public function on(string $side, Money $money): string
    {
        return $this->dc === $side ? $this->amount : $money->negate($this->amount);
    }

    /** "Dr 5.00" */
    public function show(Money $money): string
    {
        return $money->show($this->dc, $this->amount);
    }
}
