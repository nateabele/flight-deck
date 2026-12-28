<?php
/**
 * The page around the content. Layouts fill the blocks header, aside, footer and bodyClass.
 *
 * @var \App\View\AppView $this
 * @var string $title
 * @var array<string, string> $actions
 */

use Cake\Core\Configure;

$name = Configure::read('Webzash.name');
?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title><?= h("$name | $title") ?></title>
    <link rel="icon" href="/img/webzash.svg" type="image/svg+xml">
    <link rel="stylesheet" href="/css/webzash.css">
    <?= $this->fetch("css") ?><?= $this->fetch("script") ?>

    <script src="/js/webzash.js" defer></script>
</head>
<body class="<?= $this->fetch('bodyClass') ?>">
<?php if ($this->fetch('header') !== ''): ?>
    <header class="top">
        <div class="bar">
            <button type="button" class="menu-button" aria-controls="menu" aria-expanded="false"><span class="hidden">Toggle navigation</span></button>
            <a class="brand" href="<?= h(Configure::read('Webzash.site')) ?>" target="_blank" rel="noopener"><?= h($name) ?></a>
            <?= $this->fetch('header') ?>
        </div>
    </header>
<?php endif ?>
    <main>
        <div class="heading">
            <?= $this->fetch('aside') ?>
            <h1><?= h($title) ?></h1>
<?php if ($actions !== []): ?>
            <nav class="actions" aria-label="<?= h($title) ?>">
<?php foreach ($actions as $text => $address): ?>
                <?= $this->Html->link($text, $address, ['class' => 'button']) ?>

<?php endforeach ?>
            </nav>
<?php endif ?>
        </div>
        <?= $this->Page->messages() ?>
        <?= $this->Page->mailProblem() ?>
        <?= $this->fetch('content') ?>
    </main>
    <footer>
        <?= $this->fetch('footer') ?>
        <p>Powered by <a href="<?= h(Configure::read('Webzash.site')) ?>" target="_blank" rel="noopener"><?= h($name . ' v' . Configure::read('Webzash.version')) ?></a></p>
    </footer>
</body>
</html>
