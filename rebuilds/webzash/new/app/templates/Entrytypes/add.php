<?php
/** Used for adding and for editing. @var \App\View\AppView $this */

use App\Model\Table\EntrytypesTable;
use App\View\Choices;

echo $this->Fields->open(EntrytypesTable::class);
echo $this->Fields->input('label', ['label' => 'Label']);
echo $this->Fields->input('name', ['label' => 'Name']);
echo $this->Fields->input('description', ['type' => 'textarea', 'label' => 'Description', 'rows' => 3]);
echo $this->Fields->input('numbering', [
    'label' => 'Numbering', 'options' => Choices::NUMBERING, 'hint' => 'Note : How the entry numbering is handled.',
]);
echo $this->Fields->input('prefix', ['label' => 'Prefix', 'hint' => 'Note : Prefix to add before entry numbers.']);
echo $this->Fields->input('suffix', ['label' => 'Suffix', 'hint' => 'Note : Suffix to add after entry numbers.']);
echo $this->Fields->input('zero_padding', ['label' => 'Zero Padding', 'hint' => 'Note : Number of zeros to pad before entry numbers.']);
echo $this->Fields->input('restriction_bankcash', [
    'label' => 'Restrictions', 'options' => Choices::BANK_CASH, 'hint' => 'Note : Restrictions to be placed on the ledgers selected in entry.',
]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/entrytypes/index']);
echo $this->Fields->close();
