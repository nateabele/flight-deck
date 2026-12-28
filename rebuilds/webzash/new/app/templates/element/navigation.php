<?php
/** @var \App\View\AppView $this */
$person = $this->getRequest()->getSession()->read('person');
if (!$person) {
    return;
}
$here = '/' . $this->getRequest()->getParam('area') . '/';
$link = fn(string $text, string $address): string => $this->Html->link($text, $address, str_starts_with($address, $here) ? ['aria-current' => 'true'] : []);
?>
<nav id="menu" class="menu-items">
    <ul>
        <li><?= $link('Dashboard', '/dashboard/index') ?></li>
        <li><?= $link('Accounts', '/accounts/show') ?></li>
        <li><?= $link('Entries', '/entries/index') ?></li>
        <li>
            <details class="menu">
                <summary>Reports</summary>
                <ul>
                    <li><a href="/reports/balancesheet">Balance Sheet</a></li>
                    <li><a href="/reports/profitloss">Profit &amp; Loss</a></li>
                    <li><a href="/reports/trialbalance">Trial Balance</a></li>
                    <li><a href="/reports/ledgerstatement">Ledger Statement</a></li>
                    <li><a href="/reports/ledgerentries">Ledger Entries</a></li>
                    <li><a href="/reports/reconciliation">Reconciliation</a></li>
                </ul>
            </details>
        </li>
        <li><?= $link('Search', '/search/index') ?></li>
        <li><?= $link('Settings', '/settings/index') ?></li>
        <li><?= $link('Help', '/help/index') ?></li>
    </ul>
    <ul>
<?php if ($person['role'] === 'admin'): ?>
        <li><a class="button light" href="/admin/index">Administer</a></li>
<?php endif ?>
        <li><?= $this->element('profile_menu') ?></li>
    </ul>
</nav>
