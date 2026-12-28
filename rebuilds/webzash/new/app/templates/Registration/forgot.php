<?php
/** @var \App\View\AppView $this */

use App\Model\Table\UsersTable;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('userinfo', ['label' => 'Registered username or email address']);
echo $this->Fields->buttons('Submit');
echo $this->Fields->close();
