<?php
/**
 * @var \App\View\AppView $this
 * @var \App\Listing\Listing $list
 */

use App\View\Choices;
?>
<table class="wide">
    <tr>
        <th><?= $this->Page->sort($list, 'username', 'Username') ?></th>
        <th><?= $this->Page->sort($list, 'fullname', 'Fullname') ?></th>
        <th><?= $this->Page->sort($list, 'email', 'Email') ?></th>
        <th><?= $this->Page->sort($list, 'status', 'Status') ?></th>
        <?php // Old behaviour kept: this heading sorts by status (bugs-found.json: approved-sorts-by-status). ?>
        <th><?= $this->Page->sort($list, 'status', 'Approved') ?></th>
        <th><?= $this->Page->sort($list, 'role', 'Role') ?></th>
        <th>Actions</th>
    </tr>
<?php foreach ($list->rows as $user): ?>
    <tr>
        <td><?= h($user['username']) ?></td>
        <td><?= h($user['fullname']) ?></td>
        <td><?= h($user['email']) ?></td>
        <td><?= Choices::name(Choices::USER_STATUS, $user['status']) ?></td>
        <td><?= (int)$user['admin_verified'] === 1 ? 'Yes' : 'No' ?></td>
        <td><?= Choices::name(Choices::ROLES, $user['role']) ?></td>
        <td class="row-actions">
            <a href="/wzusers/edit/<?= h($user['id']) ?>">Edit</a>
            <a href="/wzusers/resetpass/userid:<?= h($user['id']) ?>">Password</a>
            <?= $this->Fields->postButton('Delete', "/wzusers/delete/{$user['id']}", 'Are you sure you want to delete the user ?') ?>

        </td>
    </tr>
<?php endforeach ?>
</table>
<?= $this->element('pages') ?>
