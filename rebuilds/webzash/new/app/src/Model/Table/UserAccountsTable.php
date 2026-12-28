<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;

final class UserAccountsTable extends MasterTable
{
    public const string FORM = 'Wzuseraccount';

    protected function baseName(): string
    {
        return 'wzuseraccounts';
    }

    protected function rules(): array
    {
        return [
            'wzuser_id' => [
                Rule::must('notBlank', 'User id cannot be empty'),
                Rule::must('maxLength', 'User id cannot be more than 11 characters', 11),
            ],
            'wzaccount_id' => [
                Rule::must('notBlank', 'Account id cannot be empty'),
                Rule::must('maxLength', 'Account id cannot be more than 11 characters', 11),
            ],
        ];
    }
}
