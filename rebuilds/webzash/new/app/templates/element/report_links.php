<?php
/** The same report as a file or for printing. @var \App\View\AppView $this */
$here = rtrim(\App\Http\Address::path($this->getRequest()), '/');
?>
<p class="buttons report-links">
    <a class="button quiet" href="<?= h($here) ?>/downloadcsv:true">DOWNLOAD .CSV</a>
    <a class="button quiet" href="<?= h($here) ?>/downloadxls:true">DOWNLOAD .XLS</a>
    <a class="button quiet" href="<?= h($here) ?>/print:true" target="_blank">PRINT</a>
</p>
