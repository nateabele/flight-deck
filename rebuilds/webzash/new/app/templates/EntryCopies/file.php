<?php
/**
 * An entry as a file that opens anywhere. The file is the same to the byte as the ones people
 * already keep, which is why its markup is so plain and why the spacing here matters.
 *
 * Old behaviour kept: the currency symbol is written as HTML (bugs-found.json: currency-symbol-as-html).
 *
 * @var \App\View\AppView $this
 * @var \App\Books\EntryCopy $copy
 */
$row = fn(string ...$cells): string => '<tr><td>' . implode('</td><td>', $cells) . '</td></tr>';
?>
<html>

<body>

<div>

<div>
<h3><?= h($copy->books) ?></h3>
<p><?= nl2br(h($copy->address)) ?></p>
<h5><?= h($copy->type) ?> Entry</h5>
</div>

<?php
echo 'Number : ' . h($copy->number) . '<br /><br />';
echo 'Date : ' . h($copy->date) . '<br /><br />';
echo '<table border="1">';
echo "<tr><th>{$copy->sides}</th><th>Ledger</th><th>Dr Amount ({$copy->currency})</th><th>Cr Amount ({$copy->currency})</th></tr>";
foreach ($copy->lines as $line) {
    echo $row($line['side'], h($line['ledger']), $line['debit'], $line['credit']);
}
echo '<tr><td></td><td>Total</td><td id="dr-total">' . $copy->debits . '</td><td id="cr-total">' . $copy->credits . '</td></tr>';
if ($copy->debitDifference !== null) {
    echo '<tr><td></td><td>Difference</td><td id="dr-diff">' . $copy->debitDifference . '</td><td></td></tr>';
} elseif ($copy->creditDifference !== null) {
    echo '<tr><td></td><td>Difference</td><td></td><td id="cr-diff">' . $copy->creditDifference . '</td></tr>';
}
echo '</table><br />';
echo 'Narration : ' . h($copy->narration) . '<br /><br />';
?>

</div>

</body>

</html>
