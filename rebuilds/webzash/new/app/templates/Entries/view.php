<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\Dates $dates
 * @var \App\Books\EntryLines $lines
 * @var array<string, ?string> $type the type named in the address
 * @var array<string, ?string> $entry
 * @var list<array<string, ?string>> $items
 * @var array<string, array<string, ?string>> $tags
 */

$this->Html->css('entries', ['block' => true]);
$this->Html->script('entries', ['block' => true, 'defer' => true]);

// Old behaviour kept: written as HTML (bugs-found.json: currency-symbol-as-html).
$currency = "({$books->currency})";
$more = $money->compare($entry['dr_total'], $entry['cr_total']);
$page = fn(string $deed): string => "/entries/$deed/" . rawurlencode($type['label']) . "/{$entry['id']}";
?>
<p>Number : <strong><?= h($books->entryNumber($entry['number'], $entry['entrytype_id'])) ?></strong></p>
<p>Date : <strong><?= h($dates->fromSql($entry['date'])) ?></strong></p>
<table class="wide entry">
    <tr>
        <th><?= $lines->sides() ?></th>
        <th>Ledger</th>
        <th class="number">Dr Amount <?= $currency ?></th>
        <th class="number">Cr Amount <?= $currency ?></th>
    </tr>
<?php foreach ($items as $item): ?>
    <tr>
        <td><?= $lines->side($item['dc']) ?></td>
        <td><?= h($lines->name($item['ledger_id'])) ?></td>
        <td class="number"><?= $item['dc'] === 'D' ? h($item['amount']) : '' ?></td>
        <td class="number"><?= $item['dc'] === 'C' ? h($item['amount']) : '' ?></td>
    </tr>
<?php endforeach ?>
    <tr class="total">
        <td></td>
        <td>Total</td>
        <td class="number"><?= h($money->show('D', $entry['dr_total'])) ?></td>
        <td class="number"><?= h($money->show('C', $entry['cr_total'])) ?></td>
    </tr>
<?php if ($more !== 0): ?>
    <tr class="wrong-value">
        <td></td>
        <td>Difference</td>
        <td class="number"><?= $more > 0 ? h($money->show('D', $money->subtract($entry['dr_total'], $entry['cr_total']))) : '' ?></td>
        <td class="number"><?= $more < 0 ? h($money->show('C', $money->subtract($entry['cr_total'], $entry['dr_total']))) : '' ?></td>
    </tr>
<?php endif ?>
</table>
<p>Narration : <?= h($entry['narration']) ?></p>
<p>Tag : <?= $this->Page->tag($entry['tag_id'], $tags) ?></p>
<div class="buttons">
    <a class="button" href="<?= h($page('edit')) ?>">Edit</a>
    <?= $this->Fields->postButton('Delete', $page('delete'), 'Are you sure ?', 'button danger') ?>

    <?= $this->element('entry_copies', ['typeName' => $type['name']]) ?>
    <a class="button quiet" href="/entries/index">Cancel</a>
</div>
<?= $this->element('entry_email') ?>
