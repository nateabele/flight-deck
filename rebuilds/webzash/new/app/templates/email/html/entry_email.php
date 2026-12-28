<?php
/**
 * Styles are written on the elements, since mail programs drop style sheets.
 *
 * Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
 *
 * @var \App\Books\EntryCopy $copy
 */
$cell = 'style="padding:6px 10px;border:1px solid #c8d1cd;text-align:left"';
$number = 'style="padding:6px 10px;border:1px solid #c8d1cd;text-align:right"';
?>
<h3><?= h($copy->books) ?></h3>
<p><?= nl2br(h($copy->address)) ?></p>
<h4><?= h($copy->type) ?> Entry</h4>
<p>Number : <?= h($copy->number) ?></p>
<p>Date : <?= h($copy->date) ?></p>
<table style="border-collapse:collapse">
<tr>
<th <?= $cell ?>><?= h($copy->sides) ?></th>
<th <?= $cell ?>>Ledger</th>
<th <?= $number ?>>Dr Amount (<?= $copy->currency ?>)</th>
<th <?= $number ?>>Cr Amount (<?= $copy->currency ?>)</th>
</tr>
<?php foreach ($copy->lines as $line) : ?>
<tr>
<td <?= $cell ?>><?= h($line['side']) ?></td>
<td <?= $cell ?>><?= h($line['ledger']) ?></td>
<td <?= $number ?>><?= h($line['debit']) ?></td>
<td <?= $number ?>><?= h($line['credit']) ?></td>
</tr>
<?php endforeach ?>
<tr>
<td <?= $cell ?>></td>
<td <?= $cell ?>><strong>Total</strong></td>
<td <?= $number ?>><strong><?= h($copy->debits) ?></strong></td>
<td <?= $number ?>><strong><?= h($copy->credits) ?></strong></td>
</tr>
<?php if ($copy->debitDifference !== null || $copy->creditDifference !== null) : ?>
<tr>
<td <?= $cell ?>></td>
<td <?= $cell ?>>Difference</td>
<td <?= $number ?>><?= h($copy->debitDifference) ?></td>
<td <?= $number ?>><?= h($copy->creditDifference) ?></td>
</tr>
<?php endif ?>
</table>
<p>Narration : <?= h($copy->narration) ?></p>
