<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\BookKeeper;
use App\Books\FirstBooks;
use App\Books\NewBooks;
use App\Model\Table\AccountsTable;
use App\Model\Table\UserAccountsTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** The administrator's list of books: making new ones, adding, changing and removing where they are kept. */
final class BooksAdminController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'admin';
    protected const string HOME = '/wzaccounts/index';
    protected const array NEEDS = [
        'index' => self::ADMINISTRATOR, 'create' => self::ADMINISTRATOR, 'add' => self::ADMINISTRATOR,
        'edit' => self::ADMINISTRATOR, 'update' => self::ADMINISTRATOR, 'delete' => self::ADMINISTRATOR,
    ];

    /** Fields of new books that must be filled in, in the order they are asked for. */
    private const array REQUIRED = [
        'label' => 'Label is required.',
        'name' => 'Company / Personal Name is required.',
        'date_format' => 'Date format is required.',
        'currency_format' => 'Currency format is required.',
        'decimal_places' => 'Decimal places is required.',
        'fy_start' => 'Financial year start is required.',
        'fy_end' => 'Financial year end is required.',
        'db_database' => 'Database name is required.',
        'db_host' => 'Database host is required.',
        'db_port' => 'Database port is required.',
        'db_login' => 'Database login is required.',
    ];

    private const string NO_SCHEMA = 'Database schema should be empty for MySQL since it is not supported.';

    public function index(): void
    {
        $this->title('Accounts');
        $this->actions(['Create Account' => '/wzaccounts/create', 'Import Account Config' => '/wzaccounts/add', 'Back' => '/admin/index']);
        $this->listing($this->table(AccountsTable::class)->find(), ['Wzaccount.label' => 'desc']);
        $this->set('active', $this->session()->read('books.id'));
    }

    /** Makes new books in an empty database and puts them on the list. */
    public function create(): ?Response
    {
        $this->title('Create new account');
        if (!$this->wasSent()) {
            return null;
        }
        $problems = $this->makeBooks((array)$this->sent('Wzaccount'));
        if ($problems === []) {
            return $this->done('Account created.', self::HOME);
        }
        foreach ($problems as $problem) {
            $this->say($problem, 'danger');
        }

        return null;
    }

    /** Puts books that exist already on the list. */
    public function add(): ?Response
    {
        $this->title('Import Account Config');
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        $account = (array)$this->sent('Wzaccount');
        unset($account['id']);
        if ($this->hasNeedlessSchema($account)) {
            $this->say(self::NO_SCHEMA, 'danger');

            return null;
        }
        if ($this->table(AccountsTable::class)->add($account) === null) {
            $this->say('Failed to add account config. Please, try again.', 'danger');

            return null;
        }

        return $this->done('Account config added.', self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit Account Config');
        if (empty($id)) {
            return $this->refuse('Account not specified.', self::HOME);
        }
        $accounts = $this->table(AccountsTable::class);
        $row = $accounts->row($id);
        if ($row === null) {
            return $this->refuse('Account not found.', self::HOME);
        }
        if (!$this->wasSent()) {
            $this->fill('Wzaccount', $row);

            return null;
        }
        $account = (array)$this->sent('Wzaccount');
        unset($account['id']);
        if ($this->hasNeedlessSchema($account)) {
            $this->say(self::NO_SCHEMA, 'danger');

            return null;
        }
        if (!$accounts->change($id, $account)) {
            $this->say('Failed to update account config. Please, try again.', 'danger');

            return null;
        }

        return $this->done('Updated account config.', self::HOME);
    }

    /**
     * Was meant to bring books of version 5 up to date.
     *
     * Old behaviour kept: it never gets as far as opening them, so books of version 5 cannot be used
     * (bugs-found.json: old-books-never-updated). Only /Wzaccounts/update, which opens books like the
     * other addresses with a capital, can tell that they are up to date.
     */
    public function update(): Response
    {
        if ($this->books !== null) {
            return $this->refuse('Account database is already updated.', '/wzusers/account');
        }
        (new BookKeeper($this->session()))->close();

        return $this->refuse('Failed to connect to account database.', '/wzusers/account');
    }

    /** Takes books off the list; their database stays. */
    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        if (empty($id)) {
            return $this->refuse('Account not specified.', self::HOME);
        }
        $accounts = $this->table(AccountsTable::class);
        if (!$accounts->has($id)) {
            return $this->refuse('Account not found.', self::HOME);
        }
        // Old behaviour kept: the books go before the shares that point to them, so the database refuses
        // books that somebody was given, with an error page (bugs-found.json: delete-books-500).
        $this->together(function () use ($accounts, $id): void {
            $accounts->remove($id);
            $this->table(UserAccountsTable::class)->deleteAll(['wzaccount_id' => $id]);
        }, 'master');

        return $this->done('Account config deleted. Please delete the account database manually.', self::HOME);
    }

    /** @param array<string, string> $form @return list<string> what went wrong */
    private function makeBooks(array $form): array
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
        $problems = $new->prepare($form['decimal_places']);
        if ($problems !== []) {
            return $problems;
        }
        $books = new FirstBooks($new);
        $books->writeRows();
        $refused = $books->writeSettings($form);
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
        if (!filter_var($form['email'], FILTER_VALIDATE_EMAIL)) {
            return 'Email address is invalid.';
        }
        if (!in_array((float)$form['decimal_places'], [2.0, 3.0], true)) {
            return 'Decimal places can only be 2 or 3.';
        }

        return $this->hasNeedlessSchema($form) ? self::NO_SCHEMA : null;
    }

    /** Only Postgres has schemas. @param array<string, string> $account */
    private function hasNeedlessSchema(array $account): bool
    {
        return ($account['db_datasource'] ?? '') === 'Database/Mysql' && ($account['db_schema'] ?? '') !== '';
    }
}
