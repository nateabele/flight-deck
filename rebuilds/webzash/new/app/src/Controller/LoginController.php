<?php
declare(strict_types=1);

namespace App\Controller;

use App\Access\Password;
use App\Access\Roles;
use App\Books\BookKeeper;
use App\Model\Table\AccountsTable;
use App\Model\Table\SiteSettingsTable;
use App\Model\Table\UserAccountsTable;
use App\Model\Table\UsersTable;
use Cake\Core\Configure;
use Cake\Http\Response;

/** Signing in and out, and choosing the books to work on. */
final class LoginController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'user';
    protected const array OPEN = ['login', 'tplogin', 'logout'];
    protected const array NEEDS = ['account' => self::SIGNED_IN];

    /** Wrong passwords before an account is closed. */
    private const int ATTEMPTS = 5;
    private const string FAILED = 'Login failed. Please, try again.';

    public function login(): ?Response
    {
        $this->title('User Login');
        $users = $this->table(UsersTable::class);
        $site = $this->table(SiteSettingsTable::class)->row(1);

        if (Configure::read('Webzash.resetAdminPassword') === 'YES PLEASE') {
            $users->change(1, ['password' => '', 'email' => '', 'status' => '1', 'retry_count' => '0'], checked: false);

            return $this->getResponse()->withStringBody('Successfully reset password for admin user. Please re-comment the parameter in the config file to proceed.');
        }

        // Right after installation the administrator is 'admin' with the password 'admin', which
        // is stored as nothing.
        $newAdmin = $users->find()->where(['id' => '1', 'username' => 'admin', 'password' => ''])->first();
        $this->set(['defaultPassword' => $newAdmin !== null, 'firstLogin' => $newAdmin !== null && (string)$newAdmin['email'] === '']);

        if (!$this->getRequest()->is('post')) {
            return null;
        }
        $username = $this->sent('Wzuser.username');
        $password = $this->sent('Wzuser.password');
        $usesDefault = $newAdmin !== null && $username === 'admin' && $password === 'admin';
        $user = $users->find()->where(UsersTable::isAnyOf('username', $username) + ['password' => $usesDefault ? '' : Password::hash($password)])->first();

        // An empty password never lets anybody in, also not somebody whose stored password is empty.
        $problem = $user === null ? $this->countFailure($users, $username)
            : $this->reasonToWait($user, $site) ?? (Password::isTyped($username) && Password::isTyped($password) ? null : self::FAILED);
        if ($problem !== null) {
            $this->say($problem, 'danger');

            return null;
        }

        $this->signIn($user, $site);
        $users->put($user['id'], 'retry_count', '0');

        if ($user['role'] === 'admin') {
            if ($username === 'admin' && $password === 'admin' && $user['id'] === '1' && (string)$user['email'] === '') {
                $this->session()->write('firstLogin', 1);

                return $this->refuse('Please update your password, fullname and email address to continue.', '/wzusers/first');
            }
            if ($password === 'admin') {
                return $this->refuse('Warning ! You are using the default password. Please change your password.', '/wzusers/changepass');
            }
        }
        if ((int)$user['default_account'] > 0) {
            $this->session()->write('defaultBooks', $user['default_account']);
        } else {
            $this->session()->delete('defaultBooks');
        }
        if ($user['role'] === 'admin') {
            return $this->go('/admin/index');
        }
        $goTo = $this->session()->consume('goTo') ?? '/dashboard/index';

        return $this->go($goTo === '/wzusers/login' ? '/dashboard/index' : $goTo);
    }

    /** Signing in through Joomla is not part of this version; its address leads to the usual login. */
    public function tplogin(): Response
    {
        return $this->go('/wzusers/login');
    }

    public function logout(): Response
    {
        $this->session()->destroy();

        return $this->go('/wzusers/login');
    }

    /** Choosing the books to work on. */
    public function account(): ?Response
    {
        $this->title('Select account to activate');
        $this->viewBuilder()->setLayout('default');
        $accounts = $this->table(AccountsTable::class);
        $shares = $this->table(UserAccountsTable::class);
        $user = $this->table(UsersTable::class)->row($this->person('id'));
        if ($user === null) {
            $this->say('User not found.', 'danger');
            $this->set(['now' => '(NONE)', 'choices' => [], 'anyBooks' => false]);

            return null;
        }

        $now = $accounts->row($this->session()->read('books.id'));
        $this->set([
            'now' => $now['label'] ?? '(NONE)',
            'anyBooks' => $accounts->find()->count() > 0,
            'choices' => ['0' => '(NONE)'] + $accounts->openTo($user),
        ]);

        if ($this->session()->consume('books.failed')) {
            $this->say('Failed to connect to account database. Please check your connection settings.', 'danger');

            return null;
        }

        if (!$this->wasSent()) {
            $chosen = $this->session()->read('defaultBooks');
            if ($now === null && $chosen !== null) {
                $this->say('Default account selected. Kindly activate to use it.', 'success');
            }
            $this->fill('Wzuser', ['wzaccount_id' => $now['id'] ?? $chosen ?? '0']);

            return null;
        }

        $this->session()->delete('defaultBooks');
        $keeper = new BookKeeper($this->session());
        $id = $this->sent('Wzuser.wzaccount_id', '0');
        if (!is_array($id) && (float)$id === 0.0) {
            $keeper->close();

            return $this->done('All accounts deactivated.', '/wzusers/account');
        }

        $seesAll = (int)$user['all_accounts'] === 1;
        // Old behaviour kept: for somebody who may open all books, the role comes from the first
        // person these books are shared with, whoever that is (bugs-found.json: role-of-a-stranger).
        $share = $shares->find()->where(['wzaccount_id IN' => $id === [] ? [''] : (array)$id] + ($seesAll ? [] : ['wzuser_id' => $user['id']]))->first();
        if ($share === null && !$seesAll) {
            $keeper->close();

            return $this->refuse('Failed to activate account. Please, try again.', '/wzusers/account');
        }
        $account = $accounts->row($id);
        if ($account === null) {
            $keeper->close();

            return $this->refuse('Account not found.', '/wzusers/account');
        }
        $role = $share['role'] ?? null;
        $this->session()->write([
            'books.id' => $account['id'],
            'books.role' => in_array($role, Roles::ALL, true) ? $role : $this->person('role'),
        ]);

        return $this->done("Account \"{$account['label']}\" activated.", '/dashboard/index');
    }

    /** @param array<string, ?string> $user @param ?array<string, ?string> $site */
    private function signIn(array $user, ?array $site): void
    {
        unset($user['password']);
        $this->session()->renew();
        $this->session()->write([
            'person' => $user,
            'site.enable_logging' => empty($site['enable_logging']) ? 0 : 1,
            'site.row_count' => min((int)($site['row_count'] ?? 0) ?: 10, 100),
            'site.drcr_toby' => ($site['drcr_toby'] ?? '') ?: 'drcr',
        ]);
        $this->session()->delete('firstLogin');
    }

    /** Notes a wrong password; the last allowed one closes the account. */
    private function countFailure(UsersTable $users, mixed $username): string
    {
        $user = $users->find()->where(UsersTable::isAnyOf('username', $username))->first();
        if ($user === null) {
            return self::FAILED;
        }
        $before = (int)$user['retry_count'];
        if ($before >= self::ATTEMPTS - 1) {
            $users->put($user['id'], 'status', '0');

            return 'Login failed. You have exceed 5 login attempts hence your account has been disabled. Please contact your administrator to re-enable the account.';
        }
        $users->put($user['id'], 'retry_count', $before + 1);

        return sprintf('Login failed. You still have %d attempts left out of 5 before the account is disabled.', self::ATTEMPTS - 1 - $before);
    }

    /** Why somebody with the right password still cannot come in. */
    private function reasonToWait(array $user, ?array $site): ?string
    {
        return match (true) {
            (int)$user['status'] === 0 => 'User account is diabled. Please contact your administrator.',
            (int)($site['admin_verification'] ?? 1) !== 0 && (int)$user['admin_verified'] !== 1 => 'Administrator approval is pending. Please contact your administrator.',
            // Old behaviour kept: the link is shown as text (bugs-found.json: resend-link-as-text).
            (int)($site['email_verification'] ?? 1) !== 0 && (int)$user['email_verified'] !== 1 => 'Email verification is pending. Please verify your email. To resend verification email click <a href="/wzusers/resend">here</a>.',
            default => null,
        };
    }
}
