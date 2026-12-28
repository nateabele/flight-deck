<?php // Old behaviour kept: names go into the mail as they are, markup included (bugs-found.json: mail-names-not-escaped). ?>
<?php $link = $verifyAddress . '?' . http_build_query(['u' => $username, 'k' => $key]) ?>
<p>Hi <?= $fullname ?>,</p>
<p>Admin has created an account for you at <?= $sitename ?>.</p>
<?php if ($mustVerify): ?>
<p>You need to verify your email address. Please click <a href="<?= h($link) ?>">here</a> to verify your email. If you cannot see the link please copy and paste the below link in your browser to verify your email.</p>
<p><?= h($link) ?></p>
<?php endif ?>
<?php if ($mustWait): ?>
<p>Your application for an account is currently pending approval.</p>
<?php endif ?>
<p>--  <?= $sitename ?> team</p>
