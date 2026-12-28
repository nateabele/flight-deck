<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 * @var array<string, array<string, ?string>> $tags
 */
?>
<table class="wide">
    <tr>
        <th><?= $this->Page->sort($list, 'title', 'Title') ?></th>
        <th>Tag</th>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $tag): ?>
    <tr>
        <td><?= h($tag['title']) ?></td>
        <td><?= $this->Page->tag($tag['id'], $tags) ?></td>
        <td class="row-actions">
            <a href="/tags/edit/<?= h($tag['id']) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', "/tags/delete/{$tag['id']}", 'Are you sure you want to delete the tag ?') ?>

        </td>
    </tr>
<?php endforeach ?>
</table>
<?= $this->element('pages') ?>
