<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;
use Cake\ORM\TableRegistry;

final class AccountsTable extends MasterTable
{
    public const string FORM = 'Wzaccount';

    protected function baseName(): string
    {
        return 'wzaccounts';
    }

    protected function rules(): array
    {
        return [
            'label' => [
                Rule::must('notBlank', 'Account label cannot be empty'),
                Rule::must('isUnique', 'Account label is already in use'),
                Rule::must('maxLength', 'Account label cannot be more than 255 characters', 255),
                Rule::must('alphaNumeric', 'Account label can only be alpha-numeric'),
            ],
            'db_datasource' => [
                Rule::must('notBlank', 'Database type cannot be empty'),
                Rule::must('inList', 'Invalid value for database type', ['Database/Mysql', 'Database/Sqlserver', 'Database/Postgres']),
            ],
            'db_database' => [
                Rule::must('notBlank', 'Database name cannot be empty'),
                Rule::must('maxLength', 'Database name cannot be more than 255 characters', 255),
            ],
            'db_host' => [
                Rule::must('notBlank', 'Database host cannot be empty'),
                Rule::must('maxLength', 'Database host cannot be more than 255 characters', 255),
            ],
            'db_port' => [
                Rule::must('numeric', 'Port is not a valid number'),
                Rule::must('atLeast', 'Port should be more than 0', 0),
                Rule::must('atMost', 'Port should be less than 65000', 65000),
                Rule::must('countingNumber', 'Port cannot contain a decimal point'),
            ],
            'db_login' => [
                Rule::must('maxLength', 'Database login cannot be more than 255 characters', 255),
            ],
            'db_password' => [
                Rule::may('maxLength', 'Database password cannot be more than 255 characters', 255),
            ],
            'db_prefix' => [
                Rule::may('maxLength', 'Database name cannot be more than 255 characters', 255),
            ],
            'db_persistent' => [
                Rule::must('notBlank', 'Database persistent connection cannot be empty'),
                Rule::must('boolean', 'Invalid value for database persistent connection'),
            ],
            'db_schema' => [
                Rule::may('maxLength', 'Database schema cannot be more than 255 characters', 255)->whenSent(),
            ],
            'db_unixsocket' => [
                Rule::may('maxLength', 'Database unixsocket cannot be more than 255 characters', 255)->whenSent(),
            ],
            'db_settings' => [
                Rule::may('maxLength', 'Database settings cannot be more than 255 characters', 255),
            ],
        ];
    }

    /**
     * The books somebody may work on.
     *
     * @param array<string, ?string> $user a row of the users table
     * @return array<string, string> id => label
     */
    public function openTo(array $user): array
    {
        if ((int)$user['all_accounts'] === 1) {
            return $this->find()->orderBy(['label' => 'desc'])->all()->combine('id', 'label')->toArray();
        }
        $books = [];
        foreach (TableRegistry::getTableLocator()->get(UserAccountsTable::class)->find()->where(['wzuser_id' => (string)$user['id']]) as $share) {
            $account = $this->row($share['wzaccount_id']);
            if ($account !== null) {
                $books[$account['id']] = $account['label'];
            }
        }

        return $books;
    }
}
