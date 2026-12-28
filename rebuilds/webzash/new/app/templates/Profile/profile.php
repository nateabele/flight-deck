<?php
/** @var \App\View\AppView $this */

use App\Model\Table\UsersTable;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('fullname', ['label' => 'Fullname']);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->input('default_account', [
    'label' => 'Default active account',
    'options' => $accounts,
    'hint' => 'Note : Please select (NONE) if you do not wish to set a default account.',
]);
echo $this->Fields->buttons('Submit', ['Cancel' => $back]);
echo $this->Fields->close();
