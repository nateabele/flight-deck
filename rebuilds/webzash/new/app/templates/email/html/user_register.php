<?php // Old behaviour kept: names are written as they are, markup and all (bugs-found.json: mail-names-raw). ?>
<p>Hi <?= $fullname ?>,</p>
<p>Thank you for registering at <?= $sitename ?>.</p>
<?php if ($confirmsMail): ?>
<p>You need to verify your email address. Please click <a href="<?= h($verifyAddress) ?>">here</a> to verify your email. If you cannot see the link please copy and paste the below link in your browser to verify your email.</p>
<p><?= h($verifyAddress) ?></p>
<?php endif ?>
<?php if ($waitsForApproval): ?>
<p>Your application for an account is currently pending approval.</p>
<?php endif ?>
<p>--  <?= $sitename ?> team</p>
