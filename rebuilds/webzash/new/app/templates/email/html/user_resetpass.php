<?php // Old behaviour kept: names go into the mail as they are, markup included (bugs-found.json: mail-names-not-escaped). ?>
<p>Hi <?= $fullname ?>,</p>
<p>Admin has changed the password for your account.</p>
<p>Your Username : <?= $username ?></p>
<p>New Password : <?= $password ?></p>
<p>Login <a href="<?= h($loginAddress) ?>">here</a>.</p>
<b>Please change your password immediatly after login.</b>
<p>--  <?= $sitename ?> team</p>
