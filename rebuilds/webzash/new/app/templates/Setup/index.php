<?php
/** @var \App\View\AppView $this */

use Cake\Core\Configure;
?>
<p>Please click on the desired option below</p>
<div class="buttons">
    <a class="button" href="/wzsetups/install">Install <?= h(Configure::read('Webzash.name') . ' v' . Configure::read('Webzash.version')) ?></a>
    <a class="button quiet" href="/wzsetups/upgrade">Upgrade from 2.x</a>
</div>
