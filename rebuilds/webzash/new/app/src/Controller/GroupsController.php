<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Model\Table\GroupsTable;
use App\Model\Table\LedgersTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** Groups of the chart of accounts. */
final class GroupsController extends AppController
{
    protected const string HOME = '/accounts/show';
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];
    protected const array NEEDS = ['add' => 'add group', 'edit' => 'edit group', 'delete' => 'delete group'];

    /** Assets, Liabilities, Incomes and Expenses: neither changed nor deleted. */
    private const int LAST_MAIN_GROUP = 4;

    // Old behaviour kept: only administrators are led on (bugs-found.json: groups-index-admin-only).
    public function index(): Response
    {
        return $this->go(self::HOME);
    }

    public function add(): ?Response
    {
        $this->title('Add Account Group');
        $this->set('parents', AccountTree::groupChoices());
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        if ($this->sent() === []) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        $group = $this->group();
        $added = $this->together(fn(): bool => $this->table(GroupsTable::class)->add($group) !== null
            && $this->logEvent('Added Group : ' . $group['name']) !== null);
        if (!$added) {
            $this->fill('Group', $group);
            $this->say('Failed to create account group. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Account group \"{$group['name']}\" created.", self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit Account Group');
        $groups = $this->table(GroupsTable::class);
        if (empty($id)) {
            return $this->refuse('Account group not specified.', self::HOME);
        }
        $row = $groups->row($id);
        if ($row === null) {
            return $this->refuse('Account group not found.', self::HOME);
        }
        if ((int)$id <= self::LAST_MAIN_GROUP) {
            return $this->refuse('Cannot edit basic account groups.', self::HOME);
        }
        $this->set('parents', AccountTree::groupChoices(without: $id));
        if (!$this->wasSent()) {
            $this->fill('Group', $row);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }
        $group = $this->group();
        if ($id == ($group['parent_id'] ?? null)) {
            $this->say('Account group and parent group cannot be same.', 'danger');

            return null;
        }
        $changed = $this->together(fn(): bool => $groups->change($id, $group) && $this->logEvent('Edited Group : ' . $group['name']) !== null);
        if (!$changed) {
            $this->fill('Group', $group);
            $this->say('Failed to update account group. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Account group \"{$group['name']}\" updated.", self::HOME);
    }

    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        $groups = $this->table(GroupsTable::class);
        if (empty($id)) {
            return $this->refuse('Account group not specified.', self::HOME);
        }
        $group = $groups->row($id);
        if ($group === null) {
            return $this->refuse('Account group not found.', self::HOME);
        }
        if ((int)$id <= self::LAST_MAIN_GROUP) {
            return $this->refuse('Cannot delete basic account groups.', self::HOME);
        }
        if ($groups->find()->where(['parent_id' => $id])->count() > 0) {
            return $this->refuse('Account group cannot be deleted since it has one or more child group accounts still present.', self::HOME);
        }
        if ($this->table(LedgersTable::class)->find()->where(['group_id' => $id])->count() > 0) {
            return $this->refuse('Account group cannot not be deleted since it has one or more child ledger accounts still present.', self::HOME);
        }
        $this->together(function () use ($groups, $id, $group): void {
            $groups->remove($id);
            $this->logEvent('Deleted Group : ' . $group['name']);
        });

        return $this->done("Account group \"{$group['name']}\" deleted.", self::HOME);
    }

    /** The group as it was sent; no code is stored as none, because codes must differ. @return array<string, mixed> */
    private function group(): array
    {
        $group = (array)$this->sent('Group');
        unset($group['id']);

        return ['code' => empty($group['code']) ? null : $group['code']] + $group;
    }
}
