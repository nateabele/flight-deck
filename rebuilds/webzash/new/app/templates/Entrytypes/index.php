<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 */
$columns = ['label' => 'Label', 'name' => 'Name', 'description' => 'Description', 'prefix' => 'Prefix', 'suffix' => 'Suffix', 'zero_padding' => 'Zero Padding'];
?>
<table class="wide">
    <tr>
        <?php foreach ($columns as $column => $title) : ?>
        <th><?= $this->Page->sort($list, $column, $title) ?></th>
        <?php endforeach ?>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $type) : ?>
    <tr>
        <?php foreach (array_keys($columns) as $column) : ?>
        <td><?= h($type[$column]) ?></td>
        <?php endforeach ?>
        <td class="row-actions">
            <a href="/entrytypes/edit/<?= h($type['id']) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', "/entrytypes/delete/{$type['id']}", 'Are you sure you want to delete the entry type?') ?>

        </td>
    </tr>
<?php endforeach ?>
</table>
<?= $this->element('pages') ?>
