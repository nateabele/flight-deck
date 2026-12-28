<?php
/**
 * What is known of the ledger a report is about, and its balances.
 *
 * @var array<string, ?string> $ledger
 * @var \App\Books\Money $money
 * @var array<string, \App\Books\Balance> $balances
 * @var ?bool $onlyBalances
 */
?>
<?php if (!($onlyBalances ?? false)): ?>
<table class="facts">
    <tr><td>Bank or cash account</td><td><?= $ledger['type'] === '1' ? 'Yes' : 'No' ?></td></tr>
    <tr><td>Notes</td><td><?= h($ledger['notes']) ?></td></tr>
</table>
<?php endif ?>
<table class="facts">
<?php foreach ($balances as $name => $balance): ?>
    <tr><td><?= h($name) ?></td><td class="number"><?= h($balance->show($money)) ?></td></tr>
<?php endforeach ?>
</table>
