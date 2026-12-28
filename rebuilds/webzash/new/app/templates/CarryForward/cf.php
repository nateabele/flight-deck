<?php
/**
 * @var \App\View\AppView $this
 * @var ?\App\Books\OpenBooks $books
 * @var \App\Books\Dates $dates
 */

use App\Model\Table\AccountsTable;
use App\View\Choices;

$this->Html->script('dates', ['block' => true, 'defer' => true]);
$required = ['required' => true];
$calendar = ['data-date-from' => 'WzaccountDateFormat', 'autocomplete' => 'off'] + $required;
?>
<?= $this->Fields->open(AccountsTable::class) ?>
<h2>Active account details :</h2>
<table class="facts">
    <tr><th scope="row">Name</th><td><?= h($books?->name) ?></td></tr>
    <tr><th scope="row">Email</th><td><?= h($books?->settings['email']) ?></td></tr>
    <tr><th scope="row">Currency</th><td><?= h($books?->currency) ?></td></tr>
    <tr><th scope="row">Financial Year</th><td><?= h($dates->fromSql($books?->yearStart) . ' to ' . $dates->fromSql($books?->yearEnd)) ?></td></tr>
    <tr><th scope="row">Status</th><td><?= $books?->locked ? 'Locked' : 'Unlocked' ?></td></tr>
</table>
<p class="note">Important Note : Please manually carry forward the profit and loss balance for the current year to a ledger account like capital account for the next year, otherwise the opening balance sheet for the next year will not tally.</p>
<?php
echo $this->Fields->input('label', ['label' => 'Label', 'hint' => 'Note : It is recommended to use a descriptive label like "sample20142105" which includes both a short name and the accounting year.']);
echo $this->Fields->input('name', ['label' => 'Company / Personal Name', 'attributes' => $required]);
echo $this->Fields->input('date_format', ['label' => 'Date format', 'options' => Choices::DATE_FORMATS, 'attributes' => $required]);
echo $this->Fields->input('fy_start', ['label' => 'Financial year start', 'attributes' => $calendar + ['data-before' => 'WzaccountFyEnd']]);
echo $this->Fields->input('fy_end', ['label' => 'Financial year end', 'attributes' => $calendar + ['data-after' => 'WzaccountFyStart']]);
?>
<fieldset>
    <legend>Database Settings</legend>
    <?= $this->element('database_fields') ?>
    <?= $this->Fields->input('db_settings', ['label' => 'Database settings', 'hint' => 'Note : Any additional settings to pass on to the database connection.']) ?>
</fieldset>
<?php
echo $this->Fields->buttons('Submit', ['Cancel' => '/admin/index']);
echo $this->Fields->close();
