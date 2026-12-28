<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\EntriesTable;
use App\Model\Table\EntrytypesTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** Entry types: receipts, payments and others, with how their entries are numbered. */
final class EntrytypesController extends AppController
{
    protected const string HOME = '/entrytypes/index';
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];
    protected const array NEEDS = [
        'index' => 'view entrytype', 'add' => 'add entrytype', 'edit' => 'edit entrytype', 'delete' => 'delete entrytype',
    ];

    public function index(): void
    {
        $this->title('Entry Types');
        $this->actions(['Add Entry Type' => '/entrytypes/add']);
        $this->listing($this->table(EntrytypesTable::class)->find(), ['Entrytype.id' => 'asc']);
    }

    public function add(): ?Response
    {
        $this->title('Add Entry Type');
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        if ($this->sent() === []) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        $type = $this->sentType();
        $added = $this->together(fn(): bool => $this->table(EntrytypesTable::class)->add($type) !== null
            && $this->logEvent('Added Entry Type : ' . $type['name']) !== null);
        if (!$added) {
            $this->fill('Entrytype', $type);
            $this->say('Failed to create entry type. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Entry Type \"{$type['name']}\" created.", self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit Entry Type');
        $types = $this->table(EntrytypesTable::class);
        if (empty($id)) {
            return $this->refuse('Entry type not specified.', self::HOME);
        }
        $row = $types->row($id);
        if ($row === null) {
            return $this->refuse('Entry type not found.', self::HOME);
        }
        if (!$this->wasSent()) {
            $this->fill('Entrytype', $row);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }
        $type = $this->sentType();
        $changed = $this->together(fn(): bool => $types->change($id, $type)
            && $this->logEvent('Edited Entrytype : ' . $type['name']) !== null);
        if (!$changed) {
            $this->fill('Entrytype', $type);
            $this->say('Failed to update entry type. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Entry type \"{$type['name']}\" updated.", self::HOME);
    }

    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        $types = $this->table(EntrytypesTable::class);
        if (empty($id)) {
            return $this->refuse('Entry type not specified.', self::HOME);
        }
        $type = $types->row($id);
        if ($type === null) {
            return $this->refuse('Entry type not found.', self::HOME);
        }
        if ($this->table(EntriesTable::class)->find()->where(['entrytype_id' => $id])->count() > 0) {
            return $this->refuse('Entry type cannot be deleted since one or more entries are still using it.', self::HOME);
        }
        $this->together(function () use ($types, $id, $type): void {
            $types->remove($id);
            $this->logEvent('Deleted Entrytype : ' . $type['name']);
        });

        return $this->done("Entry type \"{$type['name']}\" deleted.", self::HOME);
    }

    /** The sent form as a row; no padding means 0. @return array<string, mixed> */
    private function sentType(): array
    {
        $type = (array)$this->sent('Entrytype');
        unset($type['id']);

        return ['base_type' => '1', 'zero_padding' => empty($type['zero_padding']) ? '0' : $type['zero_padding']] + $type;
    }
}
