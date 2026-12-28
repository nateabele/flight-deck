<?php
declare(strict_types=1);

namespace App\Books;

/**
 * What the books earned and spent, in two steps: the gross profit from the groups that affect it,
 * then the net profit from all others.
 */
final readonly class ProfitAndLoss
{
    private const int INCOMES = 3;
    private const int EXPENSES = 4;

    private function __construct(
        public ProfitAndLossPart $grossExpenses,
        public ProfitAndLossPart $grossIncomes,
        public ProfitAndLossPart $netExpenses,
        public ProfitAndLossPart $netIncomes,
    ) {
    }

    public static function of(ReportPeriod $period, Money $money): self
    {
        [$gross, $net] = array_map(
            fn(bool $isGross): array => AccountTree::several($money, [self::INCOMES, self::EXPENSES], $period->start(), $period->end(), $period->onlyOpening, $isGross),
            [true, false],
        );
        $earned = fn(array $trees): string => $money->subtract($trees[self::INCOMES]->closing->on('C', $money), $trees[self::EXPENSES]->closing->on('D', $money));
        $grossProfit = $earned($gross);
        $netProfit = $money->add($earned($net), $grossProfit);

        // The profit stands on the side of the expenses and the loss on that of the incomes, so that both sides
        // come to the same sum. The gross result is then brought down to the other side.
        [$grossGain, $grossLoss] = self::gainAndLoss($grossProfit, $money);
        [$netGain, $netLoss] = self::gainAndLoss($netProfit, $money);

        return new self(
            ProfitAndLossPart::of('Gross Expenses', 'Total Gross Expenses', 'D', $gross[self::EXPENSES], ['Gross Profit C/D' => $grossGain], $money),
            ProfitAndLossPart::of('Gross Incomes', 'Total Gross Incomes', 'C', $gross[self::INCOMES], ['Gross Loss C/D' => $grossLoss], $money),
            ProfitAndLossPart::of('Net Expenses', 'Total Expenses', 'D', $net[self::EXPENSES], ['Gross Loss B/D' => $grossLoss, 'Net Profit' => $netGain], $money),
            ProfitAndLossPart::of('Net Incomes', 'Total Incomes', 'C', $net[self::INCOMES], ['Gross Profit B/D' => $grossGain, 'Net Loss' => $netLoss], $money),
        );
    }

    /** @return array{?string, ?string} nothing earned counts as a gain of zero */
    private static function gainAndLoss(string $profit, Money $money): array
    {
        return $money->compare($profit, 0) >= 0 ? [$profit, null] : [null, $money->negate($profit)];
    }
}
