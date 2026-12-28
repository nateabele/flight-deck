<?php
$pages = [
    ['Create account', '/wzaccounts/create', 'Create a new account'],
    ['Manage accounts', '/wzaccounts/index', 'Manage existing accounts'],
    ['Manage users', '/wzusers/index', 'Manage users and permissions'],
    ['General settings', '/wzsettings/edit', 'General application settings'],
    ['System information', '/wzsettings/sysinfo', 'General system information'],
];
?>
<div class="links">
<?php foreach ($pages as [$name, $address, $about]): ?>
    <div>
        <a href="<?= h($address) ?>"><?= h($name) ?></a>
        <p><?= h($about) ?></p>
    </div>
<?php endforeach ?>
</div>
