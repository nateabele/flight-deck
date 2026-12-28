<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var ?array<string, ?string> $ledger null when none is chosen
 * @var \App\Books\Balance $before what the ledger stands at when the page begins
 * @var \App\Books\Balance $after and when it ends
 * @var list<array{entry: array<string, ?string>, balance: \App\Books\Balance}> $rows
 * @var ?bool $printing
 */

use App\Http\Address;

$this->Html->css(['entries', 'ledger-report'], ['block' => true]);
if (empty($printing)) {
    echo $this->element('ledger_choice');
}
if ($ledger === null) {
    return;
}
if (!$printing) {
    // Old behaviour kept: only one digit of the page is taken out (bugs-found.json: page-number-left-in-link).
    echo $this->element('report_links', ['here' => preg_replace('~/page:\d~', '', Address::path($this->getRequest()))]);
}
echo $this->element('report_title'), $this->element('ledger_facts', ['onlyBalances' => $printing]);

$actions = $printing ? '' : '<td class="row-actions"></td>';
// Old behaviour kept: added as floating numbers; from a hundred trillion on the total has more
// digits than such a number is written with, and shows as nothing (bugs-found.json: statement-totals-of-large-amounts).
$total = fn(string $side): string => $money->show($side, array_sum(array_map(
    fn(array $row): float => $row['entry']['dc'] === $side ? (float)$row['entry']['amount'] : 0.0,
    $rows,
)));
?>
<div class="scroll">
<table class="wide entries">
    <tr>
<?= $this->element('entry_line_heads') ?>
        <th class="number">Balance (<?= $books->currency ?>)</th>
        <?= $printing ? '' : '<th>Actions</th>' ?>

    </tr>
    <tr class="total">
        <td colspan="7">Current opening balance</td>
        <td class="number"><?= h($before->show($money)) ?></td>
        <?= $actions ?>

    </tr>
<?php foreach ($rows as ['entry' => $entry, 'balance' => $balance]):
    // A bank account or the cash box cannot owe anything.
    $isWrong = $ledger['type'] === '1' && $balance->dc === 'C' && !$money->isZero($balance->amount); ?>
    <tr<?= $isWrong ? ' class="wrong-side"' : '' ?>>
<?= $this->element('entry_line_cells', compact('entry')) ?>
        <td class="number"><?= h($balance->show($money)) ?></td>
<?= $printing ? '' : $this->element('entry_actions', compact('entry')) ?>
    </tr>
<?php endforeach ?>
    <tr class="total">
<?php if ($printing): ?>
        <td colspan="7">Current closing balance</td>
<?php else: ?>
        <td colspan="5">Current closing balance</td>
        <td class="number"><?= h($total('D')) ?></td>
        <td class="number"><?= h($total('C')) ?></td>
<?php endif ?>
        <td class="number"><?= h($after->show($money)) ?></td>
        <?= $actions ?>

    </tr>
</table>
</div>
<?= $printing ? '' : $this->element('pages') ?>
