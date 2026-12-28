<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class EntriesTable extends BooksTable
{
    public const string FORM = 'Entry';

    protected function baseName(): string
    {
        return 'entries';
    }

    protected function rules(): array
    {
        return [
            'tag_id' => [
                Rule::may('numeric', 'Tag id is not a valid number'),
                Rule::may('maxLength', 'Tag id length cannot be more than 18', 18),
                Rule::may($this->tagExists(...), 'Tag id is not valid'),
            ],
            'entrytype_id' => [
                Rule::must('notBlank', 'Entry type cannot be empty'),
                Rule::must('numeric', 'Entry type is not a valid number'),
                Rule::must('maxLength', 'Entry type length cannot be more than 18', 18),
                Rule::must($this->entryTypeExists(...), 'Entry type is not valid'),
            ],
            'number' => [
                Rule::may('numeric', 'Entry number is not a valid number'),
                Rule::may('maxLength', 'Entry number length cannot be more than 18', 18),
                Rule::may($this->numberIsFree(...), 'Entry number already exists'),
            ],
            'date' => [
                Rule::must('day', 'Invalid value for entry date'),
                Rule::must($this->afterStart(...), 'Entry date should be after financial year start'),
                Rule::must($this->beforeEnd(...), 'Entry date should be before financial year end'),
            ],
            'dr_total' => [
                Rule::must('notBlank', 'Debit total cannot be empty'),
                Rule::must('amount', 'Debit total is not a valid amount', self::$books->money->places),
                Rule::must('maxLength', 'Debit total length cannot be more than 28', 28),
                Rule::must('notNegative', 'Debit total cannot be less than 0.00'),
            ],
            'cr_total' => [
                Rule::must('notBlank', 'Credit total cannot be empty'),
                Rule::must('amount', 'Credit total is not a valid amount', self::$books->money->places),
                Rule::must('maxLength', 'Credit total length cannot be more than 28', 28),
                Rule::must('notNegative', 'Credit total cannot be less than 0.00'),
                Rule::must($this->sidesAreEqual(...), 'Credit total is not equal to debit total'),
            ],
        ];
    }

    /** The number the next entry of this type gets. */
    public function nextNumber(mixed $entryTypeId): int
    {
        $query = $this->find();
        $highest = $query->select(['highest' => $query->func()->max('number')])->where(['entrytype_id' => (string)$entryTypeId])->first();

        return (int)($highest['highest'] ?? 0) + 1;
    }

    private function tagExists(mixed $id): bool
    {
        return TableRegistry::getTableLocator()->get(TagsTable::class)->has($id);
    }

    private function entryTypeExists(mixed $id): bool
    {
        return TableRegistry::getTableLocator()->get(EntrytypesTable::class)->has($id);
    }

    /** @param array<string, mixed> $entry */
    private function numberIsFree(mixed $number, array $entry): bool
    {
        $query = $this->find()->where(['number' => (string)$number, 'entrytype_id' => (string)$entry['entrytype_id']]);
        if (!empty($entry['id'])) {
            $query->where(['id !=' => (string)$entry['id']]);
        }

        return $query->count() === 0;
    }

    /** @param array<string, mixed> $entry */
    private function sidesAreEqual(mixed $credit, array $entry): bool
    {
        // Compared as numbers: '5.0' equals '5.00'.
        return $entry['dr_total'] == $credit;
    }

    private function afterStart(mixed $date): bool
    {
        return strtotime(self::$books->yearStart . ' 00:00:00') <= strtotime($date . ' 00:00:00');
    }

    private function beforeEnd(mixed $date): bool
    {
        return strtotime(self::$books->yearEnd . ' 00:00:00') >= strtotime($date . ' 00:00:00');
    }
}
