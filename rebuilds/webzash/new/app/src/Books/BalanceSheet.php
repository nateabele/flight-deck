<?php
declare(strict_types=1);

namespace App\Books;

/** What the books own against what they owe. The two sides must come out equal. */
final readonly class BalanceSheet
{
    private const int ASSETS = 1;
    private const int LIABILITIES = 2;
    private const int INCOME = 3;
    private const int EXPENSES = 4;

    /**
     * @param string $assetsTotal positive when they stand on the debit side
     * @param string $liabilitiesTotal positive when they stand on the credit side
     * @param string $profit negative when it is a loss
     * @param Balance $openingDifference what the opening balances are out by, on the side that lacks it
     * @param string $debits the assets with a loss and a missing opening debit
     * @param string $credits the liabilities with a profit and a missing opening credit
     */
    private function __construct(
        public AccountGroup $assets,
        public AccountGroup $liabilities,
        public string $assetsTotal,
        public string $liabilitiesTotal,
        public string $profit,
        public Balance $openingDifference,
        public string $debits,
        public string $credits,
    ) {
    }

    public static function of(ReportPeriod $period, Money $money): self
    {
        $trees = AccountTree::several($money, [self::ASSETS, self::LIABILITIES, self::INCOME, self::EXPENSES], $period->start(), $period->end(), $period->onlyOpening);
        $assets = $trees[self::ASSETS]->closing->on('D', $money);
        $liabilities = $trees[self::LIABILITIES]->closing->on('C', $money);
        $profit = $money->subtract($trees[self::INCOME]->closing->on('C', $money), $trees[self::EXPENSES]->closing->on('D', $money));
        $difference = new Balances($money)->openingDifference();

        $isLoss = $money->compare($profit, 0) < 0;
        $debits = $isLoss ? $money->add($assets, $money->negate($profit)) : $assets;
        $credits = $isLoss ? $liabilities : $money->add($liabilities, $profit);
        if ($difference->dc === 'D') {
            $debits = $money->add($debits, $difference->amount);
        } else {
            $credits = $money->add($credits, $difference->amount);
        }

        return new self($trees[self::ASSETS], $trees[self::LIABILITIES], $assets, $liabilities, $profit, $difference, $debits, $credits);
    }
}
