<?php
/** Used for adding and for editing. @var \App\View\AppView $this @var array<string, string> $parents */

use App\Model\Table\GroupsTable;
use App\View\Choices;

$this->Html->script(['find-in-list', 'groups'], ['block' => true, 'defer' => true]);

echo $this->Fields->open(GroupsTable::class);
echo $this->Fields->input('name', ['label' => 'Group name']);
echo $this->Fields->input('code', ['label' => 'Group code (optional)']);
echo $this->Fields->input('parent_id', ['label' => 'Parent group', 'options' => $parents, 'class' => 'find-in-list']);
?>
<div id="AffectsGross">
<?= $this->Fields->input('affects_gross', [
    'type' => 'radio',
    'options' => Choices::PROFIT,
    'default' => '1',
    'legend' => 'Affects',
    'hint' => 'Note : Changes to whether it affects Gross or Net Profit & Loss is reflected in final Profit & Loss statement.',
]) ?>
</div>
<?php
echo $this->Fields->buttons('Submit', ['Cancel' => '/accounts/show']);
echo $this->Fields->close();
