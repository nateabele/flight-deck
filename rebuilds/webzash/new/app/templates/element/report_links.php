<?php
/**
 * The same report as a file or for printing.
 *
 * @var \App\View\AppView $this
 * @var ?string $here the report's address, when it is not the present one
 */
$here = rtrim($here ?? \App\Http\Address::path($this->getRequest()), '/');
?>
<p class="buttons report-links">
    <a class="button quiet" href="<?= h($here) ?>/downloadcsv:true">DOWNLOAD .CSV</a>
    <a class="button quiet" href="<?= h($here) ?>/downloadxls:true">DOWNLOAD .XLS</a>
    <?php // Old behaviour kept: this address is escaped twice (bugs-found.json: print-address-escaped-twice). ?>
    <a class="button quiet" href="<?= h(h($here)) ?>/print:true" target="_blank">PRINT</a>
</p>
