<?php
declare(strict_types=1);

namespace App\Controller;

use App\Access\Password;
use App\Model\Table\SiteSettingsTable;
use App\Model\Table\UsersTable;
use Cake\Http\Response;
use Random\Randomizer;

/** Making an account for oneself, confirming one's mail address, and getting a new password. */
final class RegistrationController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'user';
    protected const array OPEN = ['register', 'verify', 'resend', 'forgot'];

    public function register(): ?Response
    {
        $this->title('User Registration');
        $site = $this->table(SiteSettingsTable::class)->row(1);
        $open = (int)($site['user_registration'] ?? 0) === 1;
        $this->set('open', $open);
        if (!$open || !$this->getRequest()->is('post')) {
            return null;
        }
        if ($this->sent() === []) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        $given = array_intersect_key((array)$this->sent('Wzuser'), ['username' => 1, 'password' => 1, 'fullname' => 1, 'email' => 1]);
        if (Password::isTooShort($given['password'] ?? null)) {
            $this->say(Password::TOO_SHORT, 'danger');

            return null;
        }

        $key = Password::key();
        $user = ['password' => Password::hash($given['password'])] + $given + [
            'timezone' => 'UTC', 'role' => 'guest', 'status' => '1', 'verification_key' => $key,
            'email_verified' => '0', 'admin_verified' => '0', 'retry_count' => '0', 'all_accounts' => '0',
        ];
        if ($this->table(UsersTable::class)->add($user) === null) {
            $this->say('Failed to create user account. Please, try again.', 'danger');

            return null;
        }
        $this->say('User account created.', 'success');
        $this->mail($given['email'], 'Your registraion details', 'user_register', [
            'fullname' => $given['fullname'],
            'confirmsMail' => (int)$site['email_verification'] === 1,
            'waitsForApproval' => (int)$site['admin_verification'] === 1,
        ] + $this->verifyAddresses($given['username'], $key));

        // Old behaviour kept: visitors may not see the list of users, so they end at the login with
        // the good news (bugs-found.json: register-leads-to-users).
        return $this->go('/wzusers/index');
    }

    /** The link from the mail. */
    public function verify(): void
    {
        $this->title('User Email Verification');
        // Old behaviour kept: whoever is signed in is signed out (bugs-found.json: public-pages-sign-out).
        $this->signOut();
        $name = $this->getRequest()->getQuery('u');
        $key = $this->getRequest()->getQuery('k');
        $users = $this->table(UsersTable::class);
        // Old behaviour kept: the link can be used again and again (bugs-found.json: verify-link-never-ends).
        $user = empty($name) || empty($key) ? null
            : $users->find()->where([self::isAnyOf('username', $name), self::isAnyOf('verification_key', $key)])->first();
        $this->set('verified', $user !== null);
        if ($user === null) {
            $this->say('Email verification failed. Please, try again.', 'danger');

            return;
        }
        $users->put($user['id'], 'email_verified', '1');
        $this->mail((string)$user['email'], 'Account verified', 'user_verify', ['fullname' => $user['fullname']]);
        $this->say('User account verified.', 'success');
    }

    /** Another verification mail. */
    public function resend(): void
    {
        $this->title('Resend Verification Email');
        $this->signOut();
        if (!$this->getRequest()->is('post')) {
            return;
        }
        $user = $this->userByNameOrMail();
        if ($user === null) {
            // Old behaviour kept: strangers learn who has an account (bugs-found.json: account-names-told).
            $this->say('Invalid username or email. Please, try again.', 'danger');

            return;
        }
        $sent = $this->mail((string)$user['email'], 'Account verification required', 'user_resend', ['fullname' => $user['fullname']]
            + $this->verifyAddresses((string)$user['username'], (string)$user['verification_key']));
        if ($sent) {
            $this->say('Verification email sent. Please check your email.', 'success');
        }
    }

    public function forgot(): ?Response
    {
        $this->title('Forgot Password');
        $this->signOut();
        if (!$this->wasSent()) {
            return null;
        }
        $users = $this->table(UsersTable::class);
        $user = $this->userByNameOrMail();
        if ($user === null) {
            $this->say('Invalid username or email. Please, try again.', 'danger');

            return null;
        }
        $password = new Randomizer()->getBytesFromString('0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ', 10);
        $users->put($user['id'], 'password', Password::hash($password));
        $sent = $this->mail((string)$user['email'], 'Your login details', 'user_forgot', [
            'username' => $user['username'], 'fullname' => $user['fullname'], 'password' => $password,
        ]);
        if ($sent) {
            $this->say('Password reset. Please check your email for more details on how to reset password.', 'success');
        }

        return $this->go('/wzusers/login');
    }

    /** @return ?array<string, ?string> whom the field 'userinfo' names */
    private function userByNameOrMail(): ?array
    {
        $given = $this->sent('Wzuser.userinfo');
        $users = $this->table(UsersTable::class);

        return $users->find()->where([self::isAnyOf('username', $given)])->first()
            ?? $users->find()->where([self::isAnyOf('email', $given)])->first();
    }

    /** A value sent as a list (u[]=ann&u[]=bob) matches when one of its items does. */
    private static function isAnyOf(string $column, mixed $given): array
    {
        return [$column . ' IN' => array_map(strval(...), array_values(array_filter((array)$given, is_scalar(...)))) ?: ['']];
    }

    /** The address in the mail, as a link needs it and as the text part writes it. @return array<string, string> */
    private function verifyAddresses(string $username, string $key): array
    {
        $page = $this->site('/wzusers/verify');

        return [
            'verifyAddress' => $page . '?' . http_build_query(['u' => $username, 'k' => $key]),
            // Old behaviour kept: a name with a space or & breaks this one (bugs-found.json: verify-link-unencoded).
            'verifyAddressAsText' => "$page?u=$username&k=$key",
        ];
    }
}
