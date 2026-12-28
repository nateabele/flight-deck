<?php
$reports = [
    ['Balance sheet', '/reports/balancesheet'],
    ['Profit and Loss statement', '/reports/profitloss'],
    ['Trial balance', '/reports/trialbalance'],
    ['Ledger statement', '/reports/ledgerstatement'],
    ['Reconciliation', '/reports/reconciliation'],
];
?>
<div class="links">
<?php foreach ($reports as [$name, $address]): ?>
    <div><a href="<?= h($address) ?>"><?= h($name) ?></a></div>
<?php endforeach ?>
</div>
