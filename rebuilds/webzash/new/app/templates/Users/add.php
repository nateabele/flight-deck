<?php
/**
 * Used for adding and for editing; only a new user gets a password here.
 *
 * @var \App\View\AppView $this
 * @var array<int|string, string> $choices books that can be shared
 */

use App\Model\Table\UsersTable;
use App\View\Choices;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('username', ['label' => 'Username']);
if ($this->getRequest()->getParam('action') === 'add') {
    echo $this->Fields->input('password', ['label' => 'Password', 'attributes' => ['autocomplete' => 'new-password']]);
}
echo $this->Fields->input('fullname', ['label' => 'Fullname']);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->input('status', ['label' => 'Status', 'options' => Choices::USER_STATUS]);
echo $this->Fields->input('email_verified', ['label' => 'Email verified', 'type' => 'checkbox']);
echo $this->Fields->input('admin_verified', ['label' => 'Administrator approved', 'type' => 'checkbox']);
echo $this->Fields->input('role', ['label' => 'Role', 'options' => Choices::ROLES]);
echo $this->Fields->input('wzaccount_ids', [
    'label' => 'Account access',
    'type' => 'checkboxes',
    'options' => $choices,
    'hint' => 'Note : Select which accounts a user can access. Selecting "ALL ACCOUNTS" will grant them access to all accounts.',
]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/wzusers/index']);
echo $this->Fields->close();
