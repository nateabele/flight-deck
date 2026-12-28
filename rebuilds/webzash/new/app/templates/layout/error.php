<?php /** @var \App\View\AppView $this */ ?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Webzash</title>
    <link rel="stylesheet" href="/css/webzash.css">
    <?= $this->fetch("css") ?><?= $this->fetch("script") ?>

</head>
<body class="narrow">
<main>
    <?= $this->Page->messages() ?>
    <?= $this->fetch('content') ?>
</main>
</body>
</html>
