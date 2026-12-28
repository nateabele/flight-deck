<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var ?array<string, ?string> $ledger null when none is chosen
 * @var ?\App\Listing\Listing $list
 * @var ?\Closure $reconciledOn the day of a line, as people write it
 * @var ?bool $printing
 */

use App\Http\Address;

$this->Html->css(['entries', 'ledger-report'], ['block' => true]);
if (empty($printing)) {
    echo $this->element('ledger_choice', ['reconciles' => true]);
}
if ($ledger === null) {
    return;
}
if (!$printing) {
    // Old behaviour kept: only one digit of the page is taken out (bugs-found.json: page-number-left-in-link).
    echo $this->element('report_links', ['here' => preg_replace('~/page:\d~', '', Address::path($this->getRequest()))]);
}
echo $this->element('report_title'), $this->element('ledger_facts', ['onlyBalances' => $printing]);
$day = function (int $row, array $entry) use ($reconciledOn, $books): string {
    $which = trim(($books->entryTypes[$entry['entrytype_id']]['name'] ?? '') . ' ' . $books->entryNumber($entry['number'], $entry['entrytype_id']));

    return $this->Fields->hidden("ReportRec.$row.id", $entry['line_id'])
        . $this->Fields->input("ReportRec.$row.recdate", [
            'type' => 'text', 'label' => false, 'default' => $reconciledOn($entry) ?: null,
            'attributes' => $books->dates->picker($books->yearStart, $books->yearEnd) + ['aria-label' => "Reconciliation date of $which"],
        ]);
};
?>
<?= $printing ? '' : $this->Fields->open('ReportRec', ['class' => 'reconcile']) ?>
<div class="scroll">
<table class="wide entries">
    <tr>
<?= $this->element('entry_line_heads', $printing ? [] : ['sorted' => $list]) ?>
        <th>Reconciliation Date</th>
    </tr>
<?php foreach ($list->rows as $row => $entry): ?>
    <tr>
<?= $this->element('entry_line_cells', compact('entry')) ?>
        <td><?= $printing ? h($reconciledOn($entry)) : $day($row, $entry) ?></td>
    </tr>
<?php endforeach ?>
</table>
</div>
<?php
if (!$printing) {
    echo $this->Fields->hidden('submitrec', '1');
    // Old behaviour kept: "Reconile" is what the button has always said (bugs-found.json: reconile).
    echo $this->Fields->buttons('Reconile');
    echo $this->Fields->close();
    echo $this->element('pages');
}
