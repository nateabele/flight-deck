<?php
/**
 * Old behaviour kept: names are escaped although this is no HTML, and nothing stands between a side
 * and its ledger or between "Difference" and its amount (bugs-found.json: entry-mail-escaped,
 * entry-mail-run-together).
 *
 * @var \App\Books\EntryCopy $copy
 */
?>
<?= h($copy->books) ?>

<?= h($copy->address) ?>


<?= h($copy->type) ?> Entry


Number : <?= h($copy->number) ?>


Date : <?= h($copy->date) ?>


<?php foreach ($copy->lines as $line) : ?>
<?= h($line['side'] . $line['ledger'] . ' - ' . $line['debit'] . $line['credit']) ?>

<?php endforeach ?>

Total : <?= $copy->debits ?> & <?= $copy->credits ?>


<?php if ($copy->debitDifference !== null || $copy->creditDifference !== null) : ?>
Difference<?= $copy->debitDifference . $copy->creditDifference ?>


<?php endif ?>
Narration : <?= h($copy->narration) ?>
