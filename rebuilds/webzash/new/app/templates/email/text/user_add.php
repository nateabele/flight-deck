Hi <?= $fullname ?>,

Admin has created an account for you at <?= $sitename ?>.

<?php if ($mustVerify): ?>
You need to verify your email address. Please click <?= $verifyAddress . '?u=' . $username . '&k=' . $key ?> to verify your email.
<?php endif ?>

<?php if ($mustWait): ?>
Your application for an account is currently pending approval.
<?php endif ?>

--  <?= $sitename ?> team
