<?php
declare(strict_types=1);

namespace App\Books;

/** One of the four lists of the profit and loss statement. */
final readonly class ProfitAndLossPart
{
    /**
     * @param string $side 'D' for expenses, 'C' for incomes
     * @param string $total positive when the accounts stand on their side
     * @param array<string, ?string> $results what is added to make the sides equal; null when it stands on the other side
     */
    private function __construct(
        public string $title,
        public string $totalTitle,
        public string $side,
        public AccountGroup $accounts,
        public string $total,
        public array $results,
        public string $sum,
    ) {
    }

    /** @param array<string, ?string> $results */
    public static function of(string $title, string $totalTitle, string $side, AccountGroup $accounts, array $results, Money $money): self
    {
        $total = $accounts->closing->on($side, $money);

        return new self($title, $totalTitle, $side, $accounts, $total, $results, array_reduce($results, fn(string $sum, ?string $part): string => $money->add($sum, $part ?? '0'), $total));
    }

    /** 'Dr' or 'Cr' */
    public function sideName(): string
    {
        return $this->side === 'D' ? 'Dr' : 'Cr';
    }
}
