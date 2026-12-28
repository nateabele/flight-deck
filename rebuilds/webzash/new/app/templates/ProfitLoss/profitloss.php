<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\ReportPeriod $period
 * @var \App\Books\ProfitAndLoss $report
 * @var bool $printing
 */
if (!$printing) {
    echo $this->element('report_dates', [
        'form' => 'Profitloss', 'page' => '/reports/profitloss', 'opening' => 'Show Opening Profit and Loss Statement',
        'openingHint' => 'Note : In opening Profit and Loss Statement all ledgers and groups balance must be zero.',
    ]);
    echo $this->element('report_links');
}
echo $this->element('report_title');
?>
<table class="two-sides" role="presentation">
    <?php foreach ([[$report->grossExpenses, $report->grossIncomes], [$report->netExpenses, $report->netIncomes]] as $sides) : ?>
    <tr>
        <?php foreach ($sides as $part) : ?>
        <td>
            <table class="wide">
                <tr>
                    <?php if ($printing) : ?>
                    <th><?= h($part->title) ?></th>
                    <th class="number">(<?= $part->sideName() ?>) Amount</th>
                    <?php else : ?>
                    <th><?= h($part->title) ?> (<?= $part->sideName() ?>)</th>
                    <?php // Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html). ?>
                    <th class="number">Amount (<?= $books->currency ?>)</th>
                    <?php endif ?>
                </tr>
                <?= $this->element('report_rows', ['group' => $part->accounts, 'side' => $part->side, 'level' => 0]) ?>
            </table>
        </td>
        <?php endforeach ?>
    </tr>
    <tr>
        <?php foreach ($sides as $part) : ?>
        <?php $isWrong = $money->compare($part->total, 0) < 0 ?>
        <td>
            <table class="wide">
                <tr class="total<?= $isWrong ? ' wrong-side' : '' ?>">
                    <td><?= h($part->totalTitle) ?></td>
                    <td class="number"<?= $isWrong && !$printing ? " data-expected=\"Expecting {$part->sideName()} Balance\"" : '' ?>><?= h($money->show($part->side, $part->total)) ?></td>
                </tr>
                <?php foreach ($part->results as $name => $amount) : ?>
                <tr class="total<?= str_starts_with($name, 'Net') ? ' balanced' : '' ?>">
                    <td><?= $amount === null ? '' : h($name) ?></td>
                    <td class="number"><?= $amount === null ? '' : h($money->show('', $amount)) ?></td>
                </tr>
                <?php endforeach ?>
                <tr class="total">
                    <td>Total</td>
                    <td class="number"><?= h($money->show($part->side, $part->sum)) ?></td>
                </tr>
            </table>
        </td>
        <?php endforeach ?>
    </tr>
    <?php endforeach ?>
</table>
