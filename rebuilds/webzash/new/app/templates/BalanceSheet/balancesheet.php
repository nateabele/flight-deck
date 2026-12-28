<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\ReportPeriod $period
 * @var \App\Books\BalanceSheet $report
 * @var bool $printing
 */
$difference = $report->openingDifference;
$hasDifference = !$money->isZero($difference->amount);
$isBalanced = $money->compare($report->credits, $report->debits) === 0;
$isLoss = $money->compare($report->profit, 0) < 0;
// Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
$amount = "Amount ({$books->currency})";
$sides = [
    [
        'side' => 'D', 'title' => 'Assets (Dr)', 'accounts' => $report->assets,
        'total' => ['Total Assets', $report->assetsTotal], 'expected' => 'Expecting positive Dr Balance',
        'result' => $isLoss ? ['Profit & Loss Account (Net Loss)', $money->show('D', $money->negate($report->profit))] : ['', ''],
        'sum' => $report->debits,
    ],
    [
        'side' => 'C', 'title' => 'Liabilities and Owners Equity (Cr)', 'accounts' => $report->liabilities,
        'total' => ['Total Liability and Owners Equity', $report->liabilitiesTotal], 'expected' => 'Expecting positive Cr balance',
        'result' => $isLoss ? ['', ''] : ['Profit & Loss Account (Net Profit)', $money->show('C', $report->profit)],
        'sum' => $report->credits,
    ],
];

if ($hasDifference) {
    echo $this->Page->notice('There is a difference in opening balance of ' . $difference->show($money));
}
if (!$isBalanced) {
    echo $this->Page->notice('There is a difference in Total Liabilities and Total Assets of ' . $money->show('X', $money->subtract($report->credits, $report->debits)));
}
if (!$printing) {
    echo $this->element('report_dates', ['form' => 'Balancesheet', 'page' => '/reports/balancesheet', 'opening' => 'Show Opening Balance Sheet']);
    echo $this->element('report_links');
}
echo $this->element('report_title');
?>
<table class="two-sides" role="presentation">
    <tr>
        <?php foreach ($sides as $one) : ?>
        <td>
            <table class="wide">
                <tr>
                    <th><?= h($one['title']) ?></th>
                    <th class="number"><?= $amount ?></th>
                </tr>
                <?= $this->element('report_rows', ['group' => $one['accounts'], 'side' => $one['side'], 'level' => 0]) ?>
            </table>
        </td>
        <?php endforeach ?>
    </tr>
    <tr>
        <?php foreach ($sides as $one) : ?>
        <?php $isWrong = $money->compare($one['total'][1], 0) < 0 ?>
        <td>
            <table class="wide">
                <tr class="total<?= $isWrong ? ' wrong-side' : '' ?>">
                    <td><?= h($one['total'][0]) ?></td>
                    <td class="number"<?= $isWrong && !$printing ? ' data-expected="' . h($one['expected']) . '"' : '' ?>><?= h($money->show($one['side'], $one['total'][1])) ?></td>
                </tr>
                <tr class="total">
                    <td><?= h($one['result'][0]) ?></td>
                    <td class="number"><?= h($one['result'][1]) ?></td>
                </tr>
                <?php if ($hasDifference) : ?>
                <tr class="total wrong-side">
                    <td><?= $difference->dc === $one['side'] ? 'Diff in O/P Balance' : '' ?></td>
                    <td class="number"><?= $difference->dc === $one['side'] ? h($difference->show($money)) : '' ?></td>
                </tr>
                <?php endif ?>
                <tr class="total <?= $isBalanced ? 'balanced' : 'unbalanced' ?>">
                    <td>Total</td>
                    <td class="number"><?= h($money->show($one['side'], $one['sum'])) ?></td>
                </tr>
            </table>
        </td>
        <?php endforeach ?>
    </tr>
</table>
