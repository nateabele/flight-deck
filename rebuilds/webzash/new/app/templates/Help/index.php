<?php
$places = [
    ['Wiki', 'https://github.com/prashants/webzash/wiki'],
    ['Report Bugs', 'https://github.com/prashants/webzash/issues'],
    ['Discussion Groups', 'https://groups.google.com/forum/#!forum/webzash-help'],
    ['Videos', 'http://webzash.org/help'],
    ['Contact', 'https://webzash.org'],
];
?>
<div class="links">
<?php foreach ($places as [$name, $address]): ?>
    <div><a href="<?= h($address) ?>" target="_blank" rel="noopener"><?= h($name) ?></a></div>
<?php endforeach ?>
</div>
