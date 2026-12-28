<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\Dates $dates
 * @var \App\Books\OpenBooks $books
 * @var array<int|string, string> $ledgers
 * @var array<int|string, string> $types
 * @var array<int|string, string> $tagChoices
 * @var ?\App\Listing\Listing $list only after a search
 */

use App\Books\AccountTree;
use App\View\Choices;

$this->Html->css('search', ['block' => true]);
$this->Html->script(['dates', 'choose-many', 'search'], ['block' => true, 'defer' => true]);

// Old behaviour kept: the names are escaped twice, so "Q&A" shows as "Q&amp;A" (bugs-found.json: type-choice-double-escaped).
$twice = fn(array $choices): array => array_map(h(...), $choices);
$many = ['multiple' => true, 'default' => '0', 'class' => 'choose-many'];
$range = fn(string $name, string $label): string => '<table class="range"><tr><td>'
    . $this->Fields->input("{$name}_restriction", ['label' => false, 'options' => Choices::RANGES, 'attributes' => ['data-range' => true, 'aria-label' => "$label: range"]])
    . '</td><td>' . $this->Fields->input("{$name}1", ['label' => false, 'attributes' => ['aria-label' => $label]])
    . '</td><td data-second>and</td><td data-second>' . $this->Fields->input("{$name}2", ['label' => false, 'attributes' => ['aria-label' => "$label: to"]])
    . '</td></tr></table>';

echo $this->Fields->open('Search');
echo $this->Fields->input('ledger_ids', ['label' => 'Ledgers', 'options' => $ledgers, 'disabled' => AccountTree::closed($ledgers)] + $many);
echo $this->Fields->input('entrytype_ids', ['label' => 'Entrytypes', 'options' => $twice($types)] + $many);
?>
<div class="field"><label for="SearchEntrynumber1">Entry Number</label><?= $range('entrynumber', 'Entry number') ?></div>
<?= $this->Fields->input('amount_dc', ['label' => 'Dr or Cr', 'options' => ['0' => '(ANY)', 'D' => 'Dr', 'C' => 'Cr']]) ?>
<div class="field"><label for="SearchAmount1">Amount</label><?= $range('amount', 'Amount') ?></div>
<?php
echo $this->Fields->input('fromdate', ['label' => 'From date', 'attributes' => $dates->picker($books->yearStart, $books->yearEnd, before: 'SearchTodate')]);
echo $this->Fields->input('todate', ['label' => 'To date', 'attributes' => $dates->picker($books->yearStart, $books->yearEnd, after: 'SearchFromdate')]);
echo $this->Fields->input('tag_ids', ['label' => 'Tags', 'options' => $twice($tagChoices)] + $many);
echo $this->Fields->input('narration', ['label' => 'Narration contains']);
echo $this->Fields->buttons('Search', ['Clear' => '/search/index']);
echo $this->Fields->close();

if (isset($list)) {
    echo $this->element('found_lines'), $this->element('pages');
}
