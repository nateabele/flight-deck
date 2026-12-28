<?php
$settings = [
    ['Account settings', '/settings/account', 'Setup account details, currency, time, etc.'],
    ['Carry forward', '/settings/cf', 'Carry forward account to next financial year'],
    ['Email settings', '/settings/email', 'Setup outgoing email'],
    ['Printer settings', '/settings/printer', 'Setup printing options for entries, reports, etc.'],
    ['Download backup', '/settings/backup', 'Download backup of current accounts data'],
    ['Tags', '/tags/index', 'Manage tags'],
    ['Entry Types', '/entrytypes/index', 'Manage entry types'],
    ['Lock account', '/settings/lock', 'Lock account to prevent further changes'],
];
?>
<div class="links">
<?php foreach ($settings as [$name, $address, $about]): ?>
    <div><a href="<?= h($address) ?>"><?= h($name) ?></a><p><?= h($about) ?></p></div>
<?php endforeach ?>
</div>
