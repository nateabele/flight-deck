<?php
/** @var \App\View\AppView $this @var bool $open */

use App\Model\Table\UsersTable;

if (!$open): ?>
<h4>Sorry, user registration is disabled.</h4>
<div class="buttons"><a class="button" href="/wzusers/login">Login</a></div>
<?php
    return;
endif;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('username', ['label' => 'Username']);
echo $this->Fields->input('password', ['label' => 'Password', 'attributes' => ['autocomplete' => 'new-password']]);
echo $this->Fields->input('fullname', ['label' => 'Fullname']);
echo $this->Fields->input('email', ['label' => 'Email']);
echo $this->Fields->buttons('Register', ['Login' => '/wzusers/login']);
echo $this->Fields->close();
