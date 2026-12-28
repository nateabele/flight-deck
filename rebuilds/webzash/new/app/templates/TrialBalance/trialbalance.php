<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\AccountGroup $chart
 * @var string $subtitle
 * @var bool $printing
 */
// Old behaviour kept: written as HTML (bugs-found.json: currency-symbol-as-html).
$currency = "({$books->currency})";
$balanced = $money->compare($chart->debits, $chart->credits) === 0;
echo $printing ? '' : $this->element('report_links');
echo $this->element('report_title');
?>
<table class="wide">
    <thead>
        <th>Account Name</th>
        <th>Type</th>
        <th class="number">O/P Balance <?= $currency ?></th>
        <th class="number">Debit Total <?= $currency ?></th>
        <th class="number">Credit Total <?= $currency ?></th>
        <th class="number">C/L Balance <?= $currency ?></th>
    </thead>
    <tbody>
        <?= $this->element('trial_balance_rows', ['group' => $chart, 'level' => 0]) ?>
        <tr class="total <?= $balanced ? 'balanced' : 'unbalanced' ?>">
            <td>TOTAL</td>
            <td></td>
            <td></td>
            <td class="number"><?= h($money->show('D', $chart->debits)) ?></td>
            <td class="number"><?= h($money->show('C', $chart->credits)) ?></td>
            <td></td>
            <td class="spare"></td>
        </tr>
    </tbody>
</table>
