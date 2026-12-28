<?php
/**
 * What a search found: one row for each line of an entry, the line itself standing out.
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
?>
<div class="scroll">
<table class="wide entries">
    <tr>
        <th><?= $this->Page->sort($list, 'date', 'Date') ?></th>
        <th><?= $this->Page->sort($list, 'number', 'Number') ?></th>
        <th>Ledger</th>
        <th><?= $this->Page->sort($list, 'entrytype_id', 'Type') ?></th>
        <th><?= $this->Page->sort($list, 'tag_id', 'Tag') ?></th>
        <th class="number"><?= h("Debit Amount ($books->currency)") ?></th>
        <th class="number"><?= h("Credit Amount ($books->currency)") ?></th>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $entry):
    $type = $books->entryTypes[$entry['entrytype_id']] ?? ['label' => '', 'name' => ''];
    $narration = (string)$entry['narration'];
    $page = fn(string $deed): string => Address::to("/entries/$deed", [$type['label'], $entry['id']]);
    $amount = fn(string $side): string => match ($entry['dc']) {
        $side => $money->show($side, $entry['amount']),
        'D', 'C' => '',
        default => 'ERROR',
    }; ?>
    <tr>
        <td><?= h($dates->fromSql($entry['date'])) ?></td>
        <td><?= h($books->entryNumber($entry['number'], $entry['entrytype_id'])) ?></td>
        <td>
            <?= $lines->html($entry['id'], $entry['line_id']) ?>

<?php if ($narration !== ''): ?>
            <?php // Old behaviour kept: cut after 60 bytes of the escaped text, which may split a letter or an entity (bugs-found.json: narration-cut-mid-letter). ?>
            <div class="narration"><?= substr(h($narration), 0, 60) . (strlen($narration) > 60 ? '...' : '') ?></div>
<?php endif ?>
        </td>
        <td><?= h($type['name']) ?></td>
        <td><?= $this->Page->tag($entry['tag_id'], $tags) ?></td>
        <td class="number"><?= h($amount('D')) ?></td>
        <td class="number"><?= h($amount('C')) ?></td>
        <td class="row-actions">
            <a href="<?= h($page('view')) ?>">View</a>
            <a href="<?= h($page('edit')) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', $page('delete'), 'Are you sure you want to delete the entry ?') ?>

        </td>
    </tr>
<?php endforeach ?>
</table>
</div>
