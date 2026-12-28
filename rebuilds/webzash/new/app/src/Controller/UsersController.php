<?php
declare(strict_types=1);

namespace App\Controller;

use App\Access\Password;
use App\Model\Table\AccountsTable;
use App\Model\Table\SiteSettingsTable;
use App\Model\Table\UserAccountsTable;
use App\Model\Table\UsersTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** The administrator's side of users: the list, adding, changing, deleting, and giving a new password. */
final class UsersController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'admin';
    protected const string HOME = '/wzusers/index';
    protected const array NEEDS = [
        'index' => self::ADMINISTRATOR, 'add' => self::ADMINISTRATOR, 'edit' => self::ADMINISTRATOR,
        'delete' => self::ADMINISTRATOR, 'resetpass' => self::ADMINISTRATOR,
    ];

    /** What the form for changing a user may change; the password has a page of its own. */
    private const array CHANGEABLE = [
        'username', 'fullname', 'email', 'role', 'status', 'email_verified', 'admin_verified',
        'verification_key', 'retry_count', 'all_accounts',
    ];

    public function index(): void
    {
        $this->title('Users');
        $this->actions(['Add User' => '/wzusers/add', 'Back' => '/admin/index']);
        $this->listing($this->table(UsersTable::class)->find(), ['Wzuser.username' => 'asc']);
    }

    public function add(): ?Response
    {
        $this->title('Add User');
        $site = $this->table(SiteSettingsTable::class)->row(1);
        if ($site === null) {
            return $this->refuse('Please update your settings below before adding any users.', '/wzsettings/edit');
        }
        $this->set('choices', $this->booksToShare());
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        if ($this->sent() === []) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        $user = (array)$this->sent('Wzuser');
        unset($user['id']);
        if ($this->isShort($user['password'] ?? null)) {
            return null;
        }
        [$shared, $sharesAll] = $this->sharedBooks($user);
        $key = Password::key();
        $user = [
            'password' => Password::hash($user['password']), 'verification_key' => $key,
            'all_accounts' => $sharesAll, 'retry_count' => '0', 'timezone' => 'UTC',
        ] + $user;

        $id = null;
        $added = $this->together(function () use ($user, $shared, $sharesAll, &$id): bool {
            $id = $this->table(UsersTable::class)->add($user);

            return $id !== null && ($sharesAll === '1' || $this->share($id, $shared));
        }, 'master');
        if ($id === null) {
            $this->say('Failed to create user account. Please, try again.', 'danger');

            return null;
        }
        if (!$added) {
            return $this->refuse('Failed to create user account. Please, try again.', self::HOME);
        }
        $this->mail($user['email'], 'Your registraion details', 'user_add', [
            'username' => $user['username'],
            'fullname' => $user['fullname'],
            'mustVerify' => (int)$site['email_verification'] === 1,
            'mustWait' => (int)$site['admin_verification'] === 1,
            'verifyAddress' => $this->site('/wzusers/verify'),
            'key' => $key,
        ]);

        return $this->done('User account created.', self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit User');
        if ($this->table(SiteSettingsTable::class)->row(1) === null) {
            return $this->refuse('Please update your settings below before editing any user.', '/wzsettings/edit');
        }
        $users = $this->table(UsersTable::class);
        if (empty($id)) {
            return $this->refuse('User account not specified.', self::HOME);
        }
        $row = $users->row($id);
        if ($row === null) {
            return $this->refuse('User account not found.', self::HOME);
        }
        $this->set('choices', $this->booksToShare());
        $shares = $this->table(UserAccountsTable::class);
        if (!$this->wasSent()) {
            $row['wzaccount_ids'] = (int)$row['all_accounts'] === 1 ? ['0']
                : $shares->find()->where(['wzuser_id' => $id])->all()->extract('wzaccount_id')->toList();
            $this->fill('Wzuser', $row);

            return null;
        }

        $user = (array)$this->sent('Wzuser');
        unset($user['id']);
        [$shared, $sharesAll] = $this->sharedBooks($user);
        $changed = false;
        $kept = $this->together(function () use ($users, $shares, $id, $user, $shared, $sharesAll, &$changed): bool {
            $changed = $users->change($id, [
                'verification_key' => Password::key(), 'retry_count' => '0', 'all_accounts' => $sharesAll,
            ] + $user, self::CHANGEABLE);
            if (!$changed) {
                return false;
            }
            $shares->deleteAll(['wzuser_id' => $id]);

            return $sharesAll === '1' || $this->share($id, $shared);
        }, 'master');
        if (!$changed) {
            $this->fill('Wzuser', $user);
            $this->say('Failed to update user account. Please, try again.', 'danger');

            return null;
        }

        return $kept
            ? $this->done('User account updated.', self::HOME)
            : $this->refuse('Failed to update user account. Please, try again.', self::HOME);
    }

    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        $users = $this->table(UsersTable::class);
        if (empty($id)) {
            return $this->refuse('User account not specified.', self::HOME);
        }
        if (!$users->has($id)) {
            return $this->refuse('User account not found.', self::HOME);
        }
        // Not strictly the same: /delete/01 is number 1 as well.
        if ($id == $this->person('id')) {
            return $this->refuse('Cannot delete own account.', self::HOME);
        }
        // Old behaviour kept: the person goes before the shares that point to them, so the database
        // refuses somebody who has books, with an error page (bugs-found.json: user-with-books-stays).
        $this->together(function () use ($users, $id): void {
            $users->remove($id);
            $this->table(UserAccountsTable::class)->deleteAll(['wzuser_id' => $id]);
        }, 'master');

        return $this->done('User account deleted.', self::HOME);
    }

    /** Gives somebody a new password: /wzusers/resetpass/userid:3. */
    public function resetpass(): ?Response
    {
        $this->title('Reset Password');
        $id = $this->named('userid');
        if (empty($id)) {
            return $this->refuse('User account not specified.', self::HOME);
        }
        $users = $this->table(UsersTable::class);
        $user = $users->row($id);
        if ($user === null) {
            return $this->refuse('User account not found.', self::HOME);
        }
        $this->set('username', $user['username']);
        if (!$this->wasSent()) {
            return null;
        }
        $password = $this->sent('Wzuser.new_password');
        if ($this->isShort($password)) {
            return null;
        }
        $users->put($user['id'], 'password', Password::hash($password));
        $sent = $this->mail((string)$user['email'], 'Password changed by admin', 'user_resetpass', [
            'username' => $user['username'], 'fullname' => $user['fullname'], 'password' => $password,
        ]);

        return $this->done('User password updated.' . ($sent ? ' Email sent to user with the new password.' : ''), self::HOME);
    }

    private function isShort(mixed $password): bool
    {
        if (!Password::isTooShort($password)) {
            return false;
        }
        $this->say(Password::TOO_SHORT, 'danger');

        return true;
    }

    /** @return array<int|string, string> id => label */
    private function booksToShare(): array
    {
        return ['0' => 'ALL ACCOUNTS'] + $this->table(AccountsTable::class)->find()->orderBy(['label' => 'asc'])->all()->combine('id', 'label')->toArray();
    }

    /**
     * The chosen books, and '1' when "ALL ACCOUNTS" is one of them, else '0'.
     *
     * @param array<string, mixed> $user
     * @return array{list<mixed>|null, string} null when none were chosen
     */
    private function sharedBooks(array $user): array
    {
        $chosen = $user['wzaccount_ids'] ?? null;
        if (empty($chosen)) {
            return [null, '0'];
        }
        $chosen = is_array($chosen) ? array_values($chosen) : [];
        // Old behaviour kept: whatever is not a number counts as 0, which is "ALL ACCOUNTS"
        // (bugs-found.json: odd-book-id-opens-all).
        $all = array_any($chosen, fn(mixed $id): bool => is_string($id) && (float)$id === 0.0);

        return [$chosen, $all ? '1' : '0'];
    }

    /**
     * Lets somebody work on these books. Books that are gone are passed over.
     *
     * @param list<mixed>|null $chosen
     * @return bool false when books were chosen but none could be shared
     */
    private function share(string $userId, ?array $chosen): bool
    {
        if ($chosen === null) {
            return true;
        }
        $accounts = $this->table(AccountsTable::class);
        $chosen = array_filter($chosen, fn(mixed $id): bool => is_string($id) && $accounts->has($id));
        // Old behaviour kept: when all chosen books are gone, nothing is saved at all
        // (bugs-found.json: user-lost-with-stale-books).
        $shares = $this->table(UserAccountsTable::class);

        return $chosen !== [] && array_all($chosen, fn(string $id): bool => $shares->add(['wzuser_id' => $userId, 'wzaccount_id' => $id, 'role' => '']) !== null);
    }
}
