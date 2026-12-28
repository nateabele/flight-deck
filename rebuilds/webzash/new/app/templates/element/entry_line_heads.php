<?php
/**
 * The headings over entry_line_cells.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var ?\App\Listing\Listing $sorted the list, when its columns can be sorted
 */

// Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
$currency = "({$books->currency})";
$head = fn(string $column, string $name): string => isset($sorted) ? $this->Page->sort($sorted, $column, $name) : $name;
?>
        <th><?= $head('date', 'Date') ?></th>
        <th><?= $head('number', 'Number') ?></th>
        <th>Ledger</th>
        <th><?= $head('entrytype_id', 'Type') ?></th>
        <th><?= $head('tag_id', 'Tag') ?></th>
        <th class="number">Debit Amount <?= $currency ?></th>
        <th class="number">Credit Amount <?= $currency ?></th>
