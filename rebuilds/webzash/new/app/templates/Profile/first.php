<?php
/** @var \App\View\AppView $this */

use App\Model\Table\UsersTable;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('password', ['label' => 'New Password', 'attributes' => ['autocomplete' => 'new-password']]);
echo $this->Fields->input('fullname', ['label' => 'Fullname']);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->buttons('Submit');
echo $this->Fields->close();
