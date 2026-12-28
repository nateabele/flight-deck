<?php
/** @var \App\View\AppView $this */

use App\Model\Table\UsersTable;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('existing_password', ['type' => 'password', 'label' => 'Existing password', 'attributes' => ['autocomplete' => 'current-password']]);
echo $this->Fields->input('new_password', ['type' => 'password', 'label' => 'New password', 'attributes' => ['autocomplete' => 'new-password']]);
echo $this->Fields->buttons('Submit', ['Cancel' => $back]);
echo $this->Fields->close();
