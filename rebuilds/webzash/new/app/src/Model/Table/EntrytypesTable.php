<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;

final class EntrytypesTable extends BooksTable
{
    public const string FORM = 'Entrytype';

    protected function baseName(): string
    {
        return 'entrytypes';
    }

    protected function rules(): array
    {
        return [
            'label' => [
                Rule::must('notBlank', 'Label cannot be empty'),
                Rule::must('isUnique', 'Label is already in use'),
                Rule::must('maxLength', 'Label cannot be more than 100 characters', 100),
                Rule::must('alphaNumeric', 'Label can contain only letter and digits'),
            ],
            'name' => [
                Rule::must('notBlank', 'Name cannot be empty'),
                Rule::must('isUnique', 'Name is already in use'),
                Rule::must('maxLength', 'Name cannot be more than 100 characters', 100),
            ],
            'description' => [
                Rule::may('maxLength', 'Description cannot be more than 255 characters', 255),
            ],
            'base_type' => [
                Rule::must('inList', 'Invalid option for base type', ['1']),
            ],
            'numbering' => [
                Rule::must('inList', 'Invalid option for numbering', ['1', '2', '3']),
            ],
            'prefix' => [
                Rule::may('maxLength', 'Prefix cannot be more than 255 characters', 255),
            ],
            'suffix' => [
                Rule::may('maxLength', 'Suffix cannot be more than 255 characters', 255),
            ],
            'zero_padding' => [
                Rule::may('numeric', 'Zero padding is not valid number'),
                Rule::must('atLeast', 'Zero padding should be more than 0', 0),
                Rule::must('atMost', 'Zero padding should be less than 99', 99),
                Rule::must('wholeNumber', 'Zero padding cannot contain a decimal point'),
            ],
            'restriction_bankcash' => [
                Rule::must('inList', 'Invalid option for restrictions', ['1', '2', '3', '4', '5']),
            ],
        ];
    }
}
