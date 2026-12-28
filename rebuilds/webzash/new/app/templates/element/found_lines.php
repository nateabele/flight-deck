<?php
/**
 * Lines of entries, one row for each: what a search found, or what is in a ledger.
 *
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 */
?>
<div class="scroll">
<table class="wide entries">
    <tr>
<?= $this->element('entry_line_heads', ['sorted' => $list]) ?>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $entry): ?>
    <tr>
<?= $this->element('entry_line_cells', compact('entry')), $this->element('entry_actions', compact('entry')) ?>
    </tr>
<?php endforeach ?>
</table>
</div>
