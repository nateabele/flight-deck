<?php /** @var ?\App\Books\OpenBooks $books @var string $subtitle */ ?>
<div class="report-title">
    <?= $books->name === '' ? '' : '<strong>' . h($books->name) . '</strong><br>' ?>

    <?= h($subtitle) ?>

</div>
