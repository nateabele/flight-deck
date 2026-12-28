<?php
/**
 * An entry on a sheet of its own. It has no title, so that browsers print none above it.
 *
 * Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
 *
 * @var \App\View\AppView $this
 * @var \App\Books\EntryCopy $copy
 */
?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <link rel="stylesheet" href="/css/webzash.css">
    <script src="/js/webzash.js" defer></script>
</head>
<body class="paper">
    <main>
        <h1><?= h($copy->books) ?></h1>
        <p><?= nl2br(h($copy->address)) ?></p>
        <h2><?= h($copy->type) ?> Entry</h2>
        <p>Number : <?= h($copy->number) ?></p>
        <p>Date : <?= h($copy->date) ?></p>
        <table class="wide">
            <thead>
                <tr>
                    <th><?= h($copy->sides) ?></th>
                    <th>Ledger</th>
                    <th class="number">Dr Amount (<?= $copy->currency ?>)</th>
                    <th class="number">Cr Amount (<?= $copy->currency ?>)</th>
                </tr>
            </thead>
            <tbody>
                <?php foreach ($copy->lines as $line) : ?>
                <tr>
                    <td><?= h($line['side']) ?></td>
                    <td><?= h($line['ledger']) ?></td>
                    <td class="number"><?= h($line['debit']) ?></td>
                    <td class="number"><?= h($line['credit']) ?></td>
                </tr>
                <?php endforeach ?>
                <tr class="total">
                    <td></td>
                    <td>Total</td>
                    <td class="number"><?= h($copy->debits) ?></td>
                    <td class="number"><?= h($copy->credits) ?></td>
                </tr>
                <?php if ($copy->debitDifference !== null || $copy->creditDifference !== null) : ?>
                <tr class="unbalanced">
                    <td></td>
                    <td>Difference</td>
                    <td class="number"><?= h($copy->debitDifference) ?></td>
                    <td class="number"><?= h($copy->creditDifference) ?></td>
                </tr>
                <?php endif ?>
            </tbody>
        </table>
        <p>Narration : <?= h($copy->narration) ?></p>
        <form class="no-print"><input class="button" type="button" data-print value="Print"></form>
    </main>
</body>
</html>
