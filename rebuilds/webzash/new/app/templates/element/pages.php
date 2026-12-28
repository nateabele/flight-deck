<?php
/**
 * The page numbers below a list.
 *
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 */
$step = fn(string $text, ?int $page): string => $page === null
    ? "<li class=\"off\"><span>$text</span></li>"
    : sprintf('<li><a href="%s">%s</a></li>', h($list->atPage($page)), $text);
?>
<ul class="pages">
    <?= $list->page > 1 && $list->pages > 1 ? $step('first', 1) : '' ?>

    <?= $step('prev', $list->page > 1 ? $list->page - 1 : null) ?>

<?php foreach ($list->numbers() as $number): ?>
    <?= match (true) {
        $number === '...' => '<li class="gap">...</li>',
        $number === $list->page => "<li class=\"here\"><span aria-current=\"page\">$number</span></li>",
        default => $step((string)$number, $number),
    } ?>

<?php endforeach ?>
    <?= $step('next', $list->page < $list->pages ? $list->page + 1 : null) ?>

    <?= $list->page < $list->pages ? $step('last', $list->pages) : '' ?>

</ul>
