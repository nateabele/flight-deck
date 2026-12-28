<?php
/** Used for adding and for editing. @var \App\View\AppView $this @var array<string, string> $parents */

use App\Model\Table\LedgersTable;

$this->Html->script('find-in-list', ['block' => true, 'defer' => true]);

echo $this->Fields->open(LedgersTable::class);
echo $this->Fields->input('name', ['label' => 'Ledger name']);
echo $this->Fields->input('code', ['label' => 'Ledger code (optional)']);
echo $this->Fields->input('group_id', ['label' => 'Parent group', 'options' => $parents, 'class' => 'find-in-list']);
?>
<fieldset class="side-amount">
    <legend>Opening Balance</legend>
    <table role="presentation"><tr><td><?= $this->Fields->input('op_balance_dc', ['options' => ['D' => 'Dr', 'C' => 'Cr'], 'label' => false, 'attributes' => ['aria-label' => 'Side']]) ?></td>
    <td><?= $this->Fields->input('op_balance', [
        'label' => false,
        'attributes' => ['aria-label' => 'Amount'],
        'hint' => 'Note : Assets / Expenses always have Dr balance and Liabilities / Incomes always have Cr balance.',
    ]) ?></td></tr></table>
</fieldset>
<?php
echo $this->Fields->input('type', [
    'type' => 'checkbox',
    'label' => 'Bank or cash account',
    'hint' => 'Note : Select if the ledger account is a bank or a cash account.',
]);
echo $this->Fields->input('reconciliation', [
    'type' => 'checkbox',
    'label' => 'Reconciliation',
    'hint' => 'Note : If selected the ledger account can be reconciled from Reports > Reconciliation.',
]);
echo $this->Fields->input('notes', ['type' => 'textarea', 'label' => 'Notes', 'rows' => 3]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/accounts/show']);
echo $this->Fields->close();
