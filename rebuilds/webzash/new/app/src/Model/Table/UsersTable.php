<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;

final class UsersTable extends MasterTable
{
    public const string FORM = 'Wzuser';

    protected function baseName(): string
    {
        return 'wzusers';
    }

    /**
     * The condition that finds a sent value. A value sent as a list (u[]=ann&u[]=bob) matches when
     * one of its items does; a field that was not sent matches nobody without a value either.
     *
     * @return array<string, mixed>
     */
    public static function isAnyOf(string $column, mixed $given): array
    {
        if ($given === null) {
            return ["$column IS" => null];
        }

        return ["$column IN" => array_map(strval(...), array_values(array_filter((array)$given, is_scalar(...)))) ?: ['']];
    }

    protected function rules(): array
    {
        return [
            'username' => [
                Rule::must('notBlank', 'Username cannot be empty'),
                Rule::must('isUnique', 'Username is already in use'),
                Rule::must('maxLength', 'Username cannot be more than 255 characters', 255),
            ],
            'fullname' => [
                Rule::must('notBlank', 'Fullname cannot be empty'),
                Rule::must('maxLength', 'Fullname cannot be more than 255 characters', 255),
            ],
            'password' => [
                Rule::must('notBlank', 'Password cannot be empty'),
            ],
            'email' => [
                Rule::must('notBlank', 'Email cannot be empty'),
                Rule::must('email', 'Email is not a valid email address'),
                Rule::must('isUnique', 'Email is already in use'),
            ],
            'timezone' => [
                Rule::must('notBlank', 'Timezone cannot be empty'),
            ],
            'role' => [
                Rule::must('notBlank', 'Role cannot be empty'),
                Rule::must('inList', 'Invalid value for role', ['admin', 'manager', 'accountant', 'dataentry', 'guest']),
            ],
            'status' => [
                Rule::must('notBlank', 'Status cannot be empty'),
                Rule::must('boolean', 'Invalid value for status'),
            ],
            'email_verified' => [
                Rule::must('notBlank', 'Email verified cannot be empty'),
                Rule::must('boolean', 'Invalid value for email verified'),
            ],
            'admin_verified' => [
                Rule::must('notBlank', 'Administrator approved cannot be empty'),
                Rule::must('boolean', 'Invalid value for administrator approved'),
            ],
            'retry_count' => [
                Rule::must('numeric', 'Retry count is not a valid number'),
                Rule::must('wholeNumber', 'Retry count cannot contain a decimal point'),
            ],
            'all_accounts' => [
                Rule::must('notBlank', 'All accounts access cannot be empty'),
                Rule::must('boolean', 'Invalid value for all accounts access'),
            ],
        ];
    }
}
