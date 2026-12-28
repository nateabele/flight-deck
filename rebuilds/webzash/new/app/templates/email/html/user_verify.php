<?php // Old behaviour kept: names are written as they are, markup and all (bugs-found.json: mail-names-raw). ?>
<p>Hi <?= $fullname ?>,</p>
<p>Your account has been verified.</p>
<p>You can login <a href="<?= h($loginAddress) ?>">here</a>.</p>
<p>--  <?= $sitename ?> team</p>
