<?php
/**
 * The table of entries.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\Dates $dates
 * @var \App\Books\EntryLines $lines
 * @var \App\Listing\Listing $list
 * @var array<string, array<string, ?string>> $tags
 */

use App\Http\Address;

$currency = "($books->currency)";
?>
<table class="wide entries">
    <tr>
        <th><?= $this->Page->sort($list, 'date', 'Date') ?></th>
        <th><?= $this->Page->sort($list, 'number', 'Number') ?></th>
        <th>Ledger</th>
        <th><?= $this->Page->sort($list, 'entrytype_id', 'Type') ?></th>
        <th><?= $this->Page->sort($list, 'tag_id', 'Tag') ?></th>
        <th class="number"><?= $this->Page->sort($list, 'dr_total', "Debit Amount $currency") ?></th>
        <th class="number"><?= $this->Page->sort($list, 'cr_total', "Credit Amount $currency") ?></th>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $entry):
    $type = $books->entryTypes[$entry['entrytype_id']] ?? ['label' => '', 'name' => ''];
    $narration = (string)$entry['narration'];
    $page = fn(string $deed): string => Address::to("/entries/$deed", [$type['label'], $entry['id']]); ?>
    <tr>
        <td><?= h($dates->fromSql($entry['date'])) ?></td>
        <td><?= h($books->entryNumber($entry['number'], $entry['entrytype_id'])) ?></td>
        <td>
            <?= $lines->html($entry['id']) ?>

<?php if ($narration !== ''): ?>
            <?php // Old behaviour kept: cut after 60 bytes of the escaped text, which may split a letter or an entity (bugs-found.json: narration-cut-mid-letter). ?>
            <div class="narration"><?= substr(h($narration), 0, 60) . (strlen($narration) > 60 ? '...' : '') ?></div>
<?php endif ?>
        </td>
        <td><?= h($type['name']) ?></td>
        <td><?= $this->Page->tag($entry['tag_id'], $tags) ?></td>
        <td class="number"><?= h($money->show('D', $entry['dr_total'])) ?></td>
        <td class="number"><?= h($money->show('C', $entry['cr_total'])) ?></td>
        <td class="row-actions">
            <a href="<?= h($page('view')) ?>">View</a>
            <a href="<?= h($page('edit')) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', $page('delete'), 'Are you sure you want to delete the entry ?') ?>

            <?= $this->element('entry_copies', ['entry' => $entry, 'typeName' => $type['name']]) ?>
        </td>
    </tr>
<?php endforeach ?>
</table>
