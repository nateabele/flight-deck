<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\AccountGroup $chart
 * @var \App\Books\Balance $difference
 *
 * Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
 */

if (!$money->isZero($difference->amount)) {
    echo $this->Page->notice('There is a difference in opening balance of ' . $difference->show($money));
}
?>
<table class="wide">
    <thead>
        <th>Account Name</th>
        <th>Type</th>
        <th class="number">O/P Balance (<?= $books->currency ?>)</th>
        <th class="number">C/L Balance (<?= $books->currency ?>)</th>
        <th>Actions</th>
    </thead>
    <tbody>
        <?= $this->element('chart_rows', ['group' => $chart, 'level' => 0]) ?>
    </tbody>
</table>
