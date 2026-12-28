<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Books\OpenBooks;
use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class LedgersTable extends BooksTable
{
    public const string FORM = 'Ledger';

    protected function baseName(): string
    {
        return 'ledgers';
    }

    protected function rules(): array
    {
        return [
            'group_id' => [
                Rule::must('notBlank', 'Parent group cannot be empty'),
                Rule::must('numeric', 'Parent group is not a valid number'),
                Rule::must($this->groupExists(...), 'Parent group is not valid'),
                Rule::must('maxLength', 'Parent group id length cannot be more than 18', 18),
            ],
            'name' => [
                Rule::must('notBlank', 'Ledger name cannot be empty'),
                Rule::must('isUnique', 'Ledger name is already in use'),
                Rule::must('maxLength', 'Ledger name cannot be more than 255 characters', 255),
            ],
            'code' => [
                Rule::may('isUnique', 'Ledger code is already in use'),
                Rule::may('maxLength', 'Ledger code cannot be more than 255 characters', 255),
                Rule::may($this->freeInGroups(...), 'Ledger code is already in use by a group account'),
            ],
            'op_balance' => [
                Rule::must('notBlank', 'Opening balance cannot be empty'),
                Rule::must('amount', 'Opening balance is not a valid amount', self::$books->money->places),
                Rule::must('maxLength', 'Opening balance length cannot be more than 28', 28),
                Rule::must('notNegative', 'Opening balance cannot be less than 0.00'),
            ],
            'op_balance_dc' => [
                Rule::must('notBlank', 'Opening balance Dr/Cr cannot be empty'),
                Rule::must('side', 'Invalid value for opening balance Dr/Cr'),
            ],
            'type' => [
                Rule::must('notBlank', 'Bank or cash account cannot be empty'),
                Rule::must('boolean', 'Invalid value for bank or cash account'),
                Rule::must('maxLength', 'Bank or cash account cannot be more than 2 integers', 2),
            ],
            'reconciliation' => [
                Rule::must('notBlank', 'Reconciliation cannot be empty'),
                Rule::must('boolean', 'Invalid value for reconciliation'),
            ],
            'notes' => [
                Rule::may('maxLength', 'Notes length cannot be more than 500', 500),
            ],
        ];
    }

    /** "[1200] Bank" for an id, or "ERROR" when the ledger is gone. */
    public function nameOf(mixed $id): string
    {
        $ledger = $this->row($id);

        return $ledger === null ? 'ERROR' : OpenBooks::codeAndName($ledger['code'], $ledger['name']);
    }

    private function groupExists(mixed $id): bool
    {
        return TableRegistry::getTableLocator()->get(GroupsTable::class)->has($id);
    }

    private function freeInGroups(mixed $code): bool
    {
        return empty($code) || TableRegistry::getTableLocator()->get(GroupsTable::class)->find()->where(['code' => (string)$code])->count() === 0;
    }
}
