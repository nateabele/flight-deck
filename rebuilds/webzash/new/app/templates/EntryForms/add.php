<?php
/**
 * Used for adding and for editing.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var array<string, ?string> $type
 * @var array{prefix: string, suffix: string} $affixes what stands before and after the number
 * @var array<int|string, array<string, mixed>> $lines
 * @var array<int|string, string> $tags
 * @var array<string, string> $sidesWhenEmpty
 */

use App\Model\Table\EntriesTable;

$this->Html->css('entry-form', ['block' => true]);
$this->Html->script(['dates', 'find-in-list', 'entry-form'], ['block' => true, 'defer' => true]);

$affix = fn(string $text): string => $text === '' ? '' : '<span class="affix">' . h($text) . '</span>';
$joined = $affixes['prefix'] . $affixes['suffix'] !== '';
// Old behaviour kept: written as HTML (bugs-found.json: currency-symbol-as-html).
$currency = "({$books->currency})";

echo $this->Fields->open(EntriesTable::class, ['class' => 'fields wide entry-form']);
?>
<div class="entry-head">
<?= $this->Fields->input('number', [
    'type' => 'text',
    'maxlength' => 18,
    'label' => 'Number',
    'before' => $joined ? '<div class="joined">' . $affix($affixes['prefix']) : '',
    'after' => $joined ? $affix($affixes['suffix']) . '</div>' : '',
]) ?>
<?= $this->Fields->input('date', ['type' => 'text', 'label' => 'Date', 'attributes' => $books->dates->picker($books->yearStart, $books->yearEnd)]) ?>
</div>
<div class="scroll">
<table class="wide entry-lines" data-places="<?= $books->money->places ?>" data-more="/entries/addrow/<?= h($type['restriction_bankcash']) ?>">
    <tr>
        <th><?= h($sidesTitle) ?></th>
        <th>Ledger</th>
        <th class="number">Dr Amount <?= $currency ?></th>
        <th class="number">Cr Amount <?= $currency ?></th>
        <th>Actions</th>
        <th class="number">Cur Balance <?= $currency ?></th>
    </tr>
<?php foreach ($lines as $row => $line): ?>
<?= $this->element('entry_line', compact('row', 'line') + (empty($line['dc']) ? ['sides' => $sidesWhenEmpty] : [])) ?>
<?php endforeach ?>
    <tr class="total">
        <td>Total</td>
        <td></td>
        <td class="number" data-total="D"></td>
        <td class="number" data-total="C"></td>
        <td><span class="act" role="button" tabindex="0" data-recalculate aria-label="Calculate again" title="Calculate again"></span></td>
        <td></td>
    </tr>
    <tr class="total">
        <td>Difference</td>
        <td></td>
        <td class="number" data-difference="D"></td>
        <td class="number" data-difference="C"></td>
        <td></td>
        <td></td>
    </tr>
</table>
</div>
<div class="entry-foot">
<?= $this->Fields->input('narration', ['type' => 'textarea', 'label' => 'Narration', 'rows' => 3]) ?>
<?= $this->Fields->input('tag_id', ['options' => $tags, 'label' => 'Tag']) ?>
</div>
<?= $this->Fields->buttons('Submit', ['Cancel' => '/entries/index']) ?>
<?= $this->Fields->close() ?>
