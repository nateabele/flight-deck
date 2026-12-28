<?php // Old behaviour kept: names are written as they are, markup and all (bugs-found.json: mail-names-raw). ?>
<p>Hi <?= $fullname ?>,</p>
<p>Your login details are given below :</p>
<p>Username : <?= $username ?></p>
<p>Password : <?= $password ?></p>
<p>Login <a href="<?= h($loginAddress) ?>">here</a>.</p>
<b>Please change your password immediatly after login.</b>
<p>--  <?= $sitename ?> team</p>
