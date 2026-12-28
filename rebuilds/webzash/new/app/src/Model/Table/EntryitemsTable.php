<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class EntryitemsTable extends BooksTable
{
    public const string FORM = 'Entryitem';

    protected function baseName(): string
    {
        return 'entryitems';
    }

    protected function rules(): array
    {
        return [
            'entry_id' => [
                Rule::must('notBlank', 'Entry id cannot be empty'),
                Rule::must('numeric', 'Entry id is not a valid number'),
                Rule::must('maxLength', 'Entry id length cannot be more than 18', 18),
                Rule::must($this->entryExists(...), 'Entry id is not valid'),
            ],
            'ledger_id' => [
                Rule::must('notBlank', 'Ledger id cannot be empty'),
                Rule::must('numeric', 'Ledger id is not a valid number'),
                Rule::must('maxLength', 'Ledger id length cannot be more than 18', 18),
                Rule::must($this->ledgerExists(...), 'Ledger id is not valid'),
            ],
            'amount' => [
                Rule::must('notBlank', 'Amount cannot be empty'),
                Rule::must('amount', 'Amount is not a valid amount', self::$books->money->places),
                Rule::must('maxLength', 'Amount total length cannot be more than 28', 28),
                Rule::must('notNegative', 'Amount cannot be less than 0.00'),
            ],
            'dc' => [
                Rule::must('notBlank', 'Dr/Cr cannot be empty'),
                Rule::must('side', 'Invalid value for Dr/Cr'),
            ],
            'reconciliation_date' => [
                Rule::must('moment', 'Invalid value for reconciliation date')->whenSent(),
            ],
        ];
    }

    private function entryExists(mixed $id): bool
    {
        return TableRegistry::getTableLocator()->get(EntriesTable::class)->has($id);
    }

    private function ledgerExists(mixed $id): bool
    {
        return TableRegistry::getTableLocator()->get(LedgersTable::class)->has($id);
    }
}
