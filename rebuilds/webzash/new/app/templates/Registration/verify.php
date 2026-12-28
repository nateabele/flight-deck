<?php /** @var \App\View\AppView $this @var bool $verified */ ?>
<?php if ($verified): ?>
<h4><a href="/wzusers/login">Click here to Login</a></h4>
<?php else: ?>
<h4><a href="/wzusers/resend">Click here to resend verification email</a></h4>
<?php endif ?>
