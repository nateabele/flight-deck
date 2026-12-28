<?php
/** A page made to be printed. @var \App\View\AppView $this @var string $title */
?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title><?= h("Webzash | $title") ?></title>
    <link rel="stylesheet" href="/css/webzash.css">
    <?= $this->fetch("css") ?><?= $this->fetch("script") ?>

    <script src="/js/webzash.js" defer></script>
</head>
<body class="paper">
    <main>
        <?= $this->fetch('content') ?>
    </main>
    <form class="no-print"><input class="button" type="button" data-print value="Print"></form>
</body>
</html>
