<?php
/** @var \App\View\AppView $this */

use App\Model\Table\AccountsTable;
use App\View\Choices;

$this->Html->script('dates', ['block' => true, 'defer' => true]);
$required = ['required' => true];
$calendar = ['data-date-from' => 'WzaccountDateFormat', 'autocomplete' => 'off'] + $required;

echo $this->Fields->open(AccountsTable::class);
echo $this->Fields->input('label', ['label' => 'Label', 'hint' => 'Note : It is recommended to use a descriptive label like "sample20142105" which includes both a short name and the accounting year.']);
echo $this->Fields->input('name', ['label' => 'Company / Personal Name', 'attributes' => $required]);
echo $this->Fields->input('address', ['label' => 'Address', 'type' => 'textarea', 'rows' => 3]);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->input('currency_symbol', ['label' => 'Currency symbol']);
echo $this->Fields->input('currency_format', ['label' => 'Currency format', 'options' => Choices::CURRENCY_FORMATS, 'hint' => 'Note : Check the wiki if you want to create a custom format for currency.']);
echo $this->Fields->input('decimal_places', ['label' => 'Decimal places', 'options' => Choices::DECIMAL_PLACES, 'hint' => 'Note : This options cannot be changed later on.']);
echo $this->Fields->input('date_format', ['label' => 'Date format', 'options' => Choices::DATE_FORMATS, 'attributes' => $required]);
echo $this->Fields->input('fy_start', ['label' => 'Financial year start', 'attributes' => $calendar + ['data-before' => 'WzaccountFyEnd']]);
echo $this->Fields->input('fy_end', ['label' => 'Financial year end', 'attributes' => $calendar + ['data-after' => 'WzaccountFyStart']]);
?>
<fieldset>
    <legend>Database Settings</legend>
    <?= $this->element('database_fields', ['host' => 'localhost', 'port' => '3306']) ?>
    <?= $this->Fields->input('db_settings', ['label' => 'Database settings', 'hint' => 'Note : Any additional settings to pass on to the database connection.']) ?>
</fieldset>
<?php
echo $this->Fields->buttons('Submit', ['Cancel' => '/admin/index']);
echo $this->Fields->close();
