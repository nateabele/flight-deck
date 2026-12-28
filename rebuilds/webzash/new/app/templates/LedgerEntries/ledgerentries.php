<?php
/**
 * @var \App\View\AppView $this
 * @var ?array<string, ?string> $ledger null when none is chosen
 * @var ?\App\Listing\Listing $list
 * @var ?bool $printing
 */

use App\Http\Address;

$this->Html->css(['entries', 'ledger-report'], ['block' => true]);
if (empty($printing)) {
    echo $this->element('ledger_choice');
}
if ($ledger === null) {
    return;
}
if (!$printing) {
    // Old behaviour kept: only one digit of the page is taken out (bugs-found.json: page-number-left-in-link).
    echo $this->element('report_links', ['here' => preg_replace('~/page:\d~', '', Address::path($this->getRequest()))]);
}
echo $this->element('report_title'), $this->element('ledger_facts');
if (!$printing) {
    echo $this->element('found_lines'), $this->element('pages');

    return;
}
?>
<table class="wide entries">
    <tr>
<?= $this->element('entry_line_heads') ?>
    </tr>
<?php foreach ($list->rows as $entry): ?>
    <tr>
<?= $this->element('entry_line_cells', compact('entry')) ?>
    </tr>
<?php endforeach ?>
</table>
