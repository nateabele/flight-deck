<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 * @var ?string $active the id of the books that are open
 */

use App\View\Choices;
?>
<?= $this->Page->notice('Please make sure no user is actively using any account before editing or deleting it.', 'warning') ?>
<table class="wide">
    <tr>
        <th><?= $this->Page->sort($list, 'label', 'Label') ?></th>
        <th><?= $this->Page->sort($list, 'db_datasource', 'DB Type') ?></th>
        <th><?= $this->Page->sort($list, 'db_database', 'DB Name') ?></th>
        <th><?= $this->Page->sort($list, 'db_host', 'DB Host') ?></th>
        <th><?= $this->Page->sort($list, 'db_port', 'DB Port') ?></th>
        <th><?= $this->Page->sort($list, 'db_prefix', 'DB Prefix') ?></th>
        <th><?= $this->Page->sort($list, 'db_schema', 'DB Schema') ?></th>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $account): ?>
    <tr>
        <td><?= h($account['label']) ?></td>
        <td><?= Choices::name(Choices::DATABASES_KNOWN, $account['db_datasource']) ?></td>
        <td><?= h($account['db_database']) ?></td>
        <td><?= h($account['db_host']) ?></td>
        <td><?= h($account['db_port']) ?></td>
        <td><?= h($account['db_prefix']) ?></td>
        <td><?= h($account['db_schema']) ?></td>
        <td class="row-actions">
        <?php if ($account['id'] === (string)$active): ?>
            <strong>Active</strong>
        <?php else: ?>
            <a href="/wzaccounts/edit/<?= h($account['id']) ?>">Edit</a>
            <?= $this->Fields->postButton('Delete', "/wzaccounts/delete/{$account['id']}", 'Are you sure you want to delete the account config ?') ?>

        <?php endif ?>
        </td>
    </tr>
<?php endforeach ?>
</table>
<?= $this->element('pages') ?>
