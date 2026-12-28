<?php
/** @var \App\View\AppView $this @var bool $firstLogin @var bool $defaultPassword */

use App\Model\Table\UsersTable;

if ($defaultPassword): ?>
<div class="notice <?= $firstLogin ? 'success' : 'danger' ?>" role="alert">
    <button type="button" data-dismiss><span aria-hidden="true">&times;</span> <span class="hidden">Close</span></button>
    <span><?= $firstLogin
        ? 'Since this is your first time, you can login with username as "admin" and password as "admin". Please change your password after login.'
        : 'Warning ! Password still not updated for "admin" user. Please change your password after login.' ?></span>
</div>
<?php endif;

echo $this->Fields->open(UsersTable::class);
echo $this->Fields->input('username', ['label' => 'Username', 'attributes' => ['autocomplete' => 'username', 'autofocus' => true]]);
echo $this->Fields->input('password', ['label' => 'Password', 'attributes' => ['autocomplete' => 'current-password']]);
echo $this->Fields->buttons('Login');
echo $this->Fields->close();
?>
<p><a href="/wzusers/register">Register</a> | <a href="/wzusers/forgot">Forgot Password</a></p>
