<?php
/**
 * @var \App\View\AppView $this
 * @var bool $locked
 */

use App\Model\Table\SettingsTable;
?>
<?= $this->Fields->open(SettingsTable::class) ?>
<p>Currently this account is <?= $locked ? 'locked' : 'unlocked' ?></p>
<?php
echo $this->Fields->input('account_locked', [
    'type' => 'checkbox',
    'checked' => $locked,
    'label' => 'Lock account',
    'hint' => 'Note : Once a account is locked no further changes will be permitted. You will have to unlock it to make changes.',
]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/settings/index']);
echo $this->Fields->close();
