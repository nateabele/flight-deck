<?php
/**
 * What can be done with an entry in a list.
 *
 * @var \App\View\AppView $this
 * @var \App\Books\OpenBooks $books
 * @var array<string, ?string> $entry
 */

use App\Http\Address;

$page = fn(string $deed): string => Address::to("/entries/$deed", [$books->entryTypes[$entry['entrytype_id']]['label'] ?? '', $entry['id']]);
?>
        <td class="row-actions">
            <a href="<?= h($page('view')) ?>">View</a>
            <a href="<?= h($page('edit')) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', $page('delete'), 'Are you sure you want to delete the entry ?') ?>

        </td>
