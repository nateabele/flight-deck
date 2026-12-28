<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Listing\Listing $list
 */

$this->Html->css('entries', ['block' => true]);
$this->Html->script('entries', ['block' => true, 'defer' => true]);

$choices = ['0' => 'All'];
foreach ($books->entryTypes as $type) {
    // Old behaviour kept: the name is escaped twice, so "Q&A" shows as "Q&amp;A" (bugs-found.json: type-choice-double-escaped).
    $choices[$type['label']] = h($type['name']);
}
?>
<div class="entry-tools">
    <details class="menu add-entry">
        <summary class="button">Add Entry</summary>
        <ul>
<?php foreach ($books->entryTypes as $type): ?>
            <li><?= $this->Html->link($type['name'], '/entries/add/' . rawurlencode($type['label'])) ?></li>
<?php endforeach ?>
        </ul>
    </details>
    <?= $this->Fields->open('Entry', ['class' => 'entry-filter']) ?>
        <?= $this->Fields->input('show', ['label' => 'Show', 'options' => $choices, 'attributes' => ['data-send-on-change' => true]]) ?>
    <?= $this->Fields->close() ?>
</div>
<?= $this->element('entry_rows') ?>
<?= $this->element('pages') ?>
<?= $this->element('entry_email') ?>
