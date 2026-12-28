<?php
/**
 * @var \App\View\AppView $this
 * @var string $username
 */

echo $this->Fields->open('Wzuser');
echo '<p>Reset password for user "', h($username), '"</p>';
echo $this->Fields->input('new_password', ['label' => 'New password', 'type' => 'password', 'attributes' => ['autocomplete' => 'new-password']]);
echo $this->Fields->buttons('Submit', ['Cancel' => '/wzusers/index']);
echo $this->Fields->close();
