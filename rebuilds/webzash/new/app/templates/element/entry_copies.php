<?php
/**
 * Mail, download and print an entry: signs without words. The page needs the element entry_email
 * once, and entries.js and entries.css.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var array<string, ?string> $entry
 * @var string $typeName
 */
$number = $books->entryNumber($entry['number'], $entry['entrytype_id']);
$which = trim("$typeName $number");
?>
<button type="button" class="sign mail" title="Email" aria-label="<?= h("Email $which") ?>" data-mail-entry="<?= h($entry['id']) ?>" data-type="<?= h($typeName) ?>" data-number="<?= h($number) ?>"></button>
<a class="sign download" title="Download" aria-label="<?= h("Download $which") ?>" href="/entries/download/<?= h($entry['id']) ?>"></a>
<a class="sign print" title="Print" aria-label="<?= h("Print $which") ?>" href="/entries/printpreview/<?= h($entry['id']) ?>" target="_blank" data-window></a>
