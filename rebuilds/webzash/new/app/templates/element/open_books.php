<?php
/** Which books are open, and for what year. @var \App\View\AppView $this @var ?\App\Books\OpenBooks $books */
if ($books === null || $books->name === '') {
    return;
}
?>
<p class="open-books">
    <strong><?= h($books->name) ?></strong> <a href="/wzusers/account">(change)</a><br>
    <?= h($books->dates->fromSql($books->yearStart)) ?> to <?= h($books->dates->fromSql($books->yearEnd)) ?>

</p>
