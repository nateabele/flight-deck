<?php
/**
 * The cells of one line of an entry: day, number, ledgers, type, tag and the amount on its side.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var \App\Books\Money $money
 * @var \App\Books\Dates $dates
 * @var \App\Books\EntryLines $lines
 * @var array<string, ?string> $entry with line_id, amount and dc of the line
 * @var array<string, array<string, ?string>> $tags
 */
$narration = (string)$entry['narration'];
$amount = fn(string $side): string => match ($entry['dc']) {
    $side => $money->show($side, $entry['amount']),
    'D', 'C' => '',
    default => 'ERROR',
};
?>
        <td><?= h($dates->fromSql($entry['date'])) ?></td>
        <td><?= h($books->entryNumber($entry['number'], $entry['entrytype_id'])) ?></td>
        <td>
            <?= $lines->html($entry['id'], $entry['line_id']) ?>

<?php if ($narration !== ''): ?>
            <?php // Old behaviour kept: cut after 60 bytes of the escaped text, which may split a letter or an entity (bugs-found.json: narration-cut-mid-letter). ?>
            <div class="narration"><?= substr(h($narration), 0, 60) . (strlen($narration) > 60 ? '...' : '') ?></div>
<?php endif ?>
        </td>
        <td><?= h($books->entryTypes[$entry['entrytype_id']]['name'] ?? '') ?></td>
        <td><?= $this->Page->tag($entry['tag_id'], $tags) ?></td>
        <td class="number"><?= h($amount('D')) ?></td>
        <td class="number"><?= h($amount('C')) ?></td>
