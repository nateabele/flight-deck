Hi <?= $fullname ?>,

Thank you for registering at <?= $sitename ?>.

<?php if ($confirmsMail): ?>
You need to verify your email address. Please click <?= $verifyAddressAsText ?> to verify your email.

<?php endif ?>
<?php if ($waitsForApproval): ?>
Your application for an account is currently pending approval.

<?php endif ?>
--  <?= $sitename ?> team
