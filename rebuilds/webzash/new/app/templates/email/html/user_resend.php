<?php // Old behaviour kept: names are written as they are, markup and all (bugs-found.json: mail-names-raw). ?>
<p>Hi <?= $fullname ?>,</p>
<p>You need to verify your email address. Please click <a href="<?= h($verifyAddress) ?>">here</a> to verify your email. If you cannot see the link please copy and paste the below link in your browser to verify your email.</p>
<p><?= h($verifyAddress) ?></p>
<p>--  <?= $sitename ?> team</p>
