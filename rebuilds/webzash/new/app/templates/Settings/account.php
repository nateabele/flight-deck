<?php
/** @var \App\View\AppView $this */

use App\Model\Table\SettingsTable;
use App\View\Choices;

$this->Html->script('dates', ['block' => true, 'defer' => true]);
// The way dates are written is chosen in this form too.
$calendar = ['data-date-from' => 'SettingDateFormat', 'autocomplete' => 'off'];

echo $this->Fields->open(SettingsTable::class);
echo $this->Fields->input('name', ['label' => 'Company / Personal Name']);
echo $this->Fields->input('address', ['type' => 'textarea', 'label' => 'Address and other details', 'rows' => 4]);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->input('currency_symbol', ['label' => 'Currency symbol']);
echo $this->Fields->input('currency_format', ['label' => 'Currency format', 'options' => Choices::CURRENCY_FORMATS]);
echo $this->Fields->input('date_format', ['label' => 'Date format', 'options' => Choices::DATE_FORMATS]);
echo $this->Fields->input('fy_start', ['type' => 'text', 'label' => 'Financial year start', 'attributes' => $calendar + ['data-before' => 'SettingFyEnd']]);
echo $this->Fields->input('fy_end', ['type' => 'text', 'label' => 'Financial year end', 'attributes' => $calendar + ['data-after' => 'SettingFyStart']]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/settings/index']);
echo $this->Fields->close();
