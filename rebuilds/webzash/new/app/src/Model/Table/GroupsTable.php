<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class GroupsTable extends BooksTable
{
    public const string FORM = 'Group';

    protected function baseName(): string
    {
        return 'groups';
    }

    protected function rules(): array
    {
        return [
            'parent_id' => [
                Rule::must('notBlank', 'Parent group cannot be empty'),
                Rule::must('numeric', 'Parent group is not a valid number'),
                Rule::must($this->has(...), 'Parent group is not valid'),
                Rule::must('maxLength', 'Parent group id length cannot be more than 18', 18),
            ],
            'name' => [
                Rule::must('notBlank', 'Group name cannot be empty'),
                Rule::must('isUnique', 'Group name is already in use'),
                Rule::must('maxLength', 'Group name cannot be more than 255 characters', 255),
            ],
            'code' => [
                Rule::may('isUnique', 'Group code is already in use'),
                Rule::may('maxLength', 'Group code cannot be more than 255 characters', 255),
                Rule::may($this->freeInLedgers(...), 'Group code is already in use by a ledger account'),
            ],
            'affects_gross' => [
                Rule::must('notBlank', 'Affects Gross or Net Profit & Loss cannot be empty'),
                Rule::must('boolean', 'Invalid value for whether the account group affects Gross or Net Profit & Loss'),
            ],
        ];
    }

    private function freeInLedgers(mixed $code): bool
    {
        return empty($code) || TableRegistry::getTableLocator()->get(LedgersTable::class)->find()->where(['code' => (string)$code])->count() === 0;
    }
}
