<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\NewBooks;
use App\Books\NextYear;
use App\Model\Table\AccountsTable;
use Cake\Http\Response;

/** Makes the books of the next year, in a database of their own, from the open ones. */
final class CarryForwardController extends AppController
{
    protected const array NEEDS = ['cf' => 'cf account'];

    /** Fields that must be filled in, in the order they are asked for. */
    private const array REQUIRED = [
        'label' => 'Label is required.',
        'name' => 'Company / Personal Name is required.',
        'date_format' => 'Date format is required.',
        'fy_start' => 'Financial year start is required.',
        'fy_end' => 'Financial year end is required.',
        'db_database' => 'Database name is required.',
        'db_host' => 'Database host is required.',
        'db_port' => 'Database port is required.',
        'db_login' => 'Database login is required.',
        'db_password' => 'Database password is required.',
    ];

    public function cf(): ?Response
    {
        $this->title('Carry Forward Account');
        if (!$this->wasSent()) {
            return null;
        }
        $form = (array)$this->sent('Wzaccount');
        $problems = $this->carryForward($form);
        if ($problems === []) {
            return $this->done('Account created.', '/wzaccounts/index');
        }
        foreach ($problems as $problem) {
            $this->say($problem, 'danger');
        }

        return null;
    }

    /** @param array<string, string> $form @return list<string> what went wrong */
    private function carryForward(array $form): array
    {
        $accounts = $this->table(AccountsTable::class);
        $account = array_filter($form, fn(string $field): bool => str_starts_with($field, 'db_'), ARRAY_FILTER_USE_KEY)
            + ['label' => $form['label'], 'db_unixsocket' => ''];
        $account['db_persistent'] = is_string($form['db_persistent'] ?? null) && (float)$form['db_persistent'] === 1.0 ? '1' : '0';

        $problem = $this->mistake($form) ?? ($accounts->check($account) ? null : array_first($accounts->errors));
        if ($problem !== null) {
            return [$problem];
        }
        $new = new NewBooks($account);
        $problems = $new->prepare($this->books->settings['decimal_places']);
        if ($problems !== []) {
            return $problems;
        }
        $year = new NextYear($this->books, $new);
        $missing = $year->copyRows();
        if ($missing !== null) {
            return ["Account database created, but could not carry forward $missing. Please, try again."];
        }
        $refused = $year->writeSettings($form['name'], $form['fy_start'], $form['fy_end'], $form['date_format']);
        if ($refused !== null) {
            return ["Account database created, but account settings could not be saved. Please, try again. Error is : \"$refused\"."];
        }
        $new->numberOn();
        if ($accounts->add($account) === null) {
            return ['Account database created, but account config could not be saved. Please, try again. Error is : "' . array_first($accounts->errors) . '".'];
        }

        return [];
    }

    /** What is wrong with the form itself. @param array<string, string> $form */
    private function mistake(array $form): ?string
    {
        if ($form['db_datasource'] === 'Database/Sqlserver') {
            return 'Sorry, currently MS SQL Server is not supported. We might add it soon, if you want to help let us know.';
        }
        if (!$this->table(AccountsTable::class)->isUnique('label', $form['label'])) {
            return 'Label is already in use. Please, try again.';
        }
        foreach (self::REQUIRED as $field => $message) {
            // "0" counts as nothing.
            if (empty($form[$field])) {
                return $message;
            }
        }
        if (strtotime($form['fy_start'] . ' 00:00:00') >= strtotime($form['fy_end'] . ' 00:00:00')) {
            return 'Financial year start date cannot be after end date.';
        }
        if ($form['db_datasource'] === 'Database/Mysql' && $form['db_schema'] !== '') {
            return 'Database schema should be empty for MySQL since it is not supported.';
        }

        return null;
    }
}
