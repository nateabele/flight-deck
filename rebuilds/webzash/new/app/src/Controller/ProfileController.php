<?php
declare(strict_types=1);

namespace App\Controller;

use App\Access\Password;
use App\Model\Table\AccountsTable;
use App\Model\Table\UsersTable;
use Cake\Http\Response;

/** The signed-in person's own details and password. */
final class ProfileController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const array NEEDS = [
        'profile' => self::SIGNED_IN, 'changepass' => self::SIGNED_IN, 'first' => self::ADMINISTRATOR,
    ];

    public function profile(): ?Response
    {
        $this->title('Update Profile');
        $user = $this->ownRow();
        if ($user === null) {
            return $this->accountGone();
        }
        $this->set('accounts', ['0' => '(NONE)'] + $this->table(AccountsTable::class)->openTo($user));
        if (!$this->wasSent()) {
            $this->fill('Wzuser', $user);

            return null;
        }

        $users = $this->table(UsersTable::class);
        $given = (array)$this->sent('Wzuser');
        // Old behaviour kept: any default account is taken (bugs-found.json: profile-any-default-account).
        if (!$users->change($user['id'], $given, ['fullname', 'email', 'default_account'])) {
            $this->say('Failed to update profile. Please, try again.', 'danger');

            return null;
        }
        if ($given['email'] === $user['email']) {
            return $this->done('Profile updated.', $this->home());
        }
        $users->put($user['id'], 'email_verified', '0');
        $users->put($user['id'], 'verification_key', Password::key());

        // Old behaviour kept: no mail is sent (bugs-found.json: email-change-locks-out).
        return $this->done('Profile updated. You need to verify your new email address, please check your email for verification details.', $this->home());
    }

    public function changepass(): ?Response
    {
        $this->title('Change Password');
        $user = $this->ownRow();
        if ($user === null) {
            return $this->accountGone();
        }
        if (!$this->wasSent()) {
            return null;
        }
        $new = $this->sent('Wzuser.new_password');
        $existing = $this->sent('Wzuser.existing_password');
        $problem = match (true) {
            Password::isTooShort($new) => Password::TOO_SHORT,
            !is_string($existing) || $user['password'] !== Password::hash($existing) => 'Your existing password does not match. Please, try again.',
            default => null,
        };
        if ($problem !== null) {
            $this->say($problem, 'danger');

            return null;
        }
        $this->table(UsersTable::class)->put($user['id'], 'password', Password::hash($new));
        $this->say('Password updated.', 'success');
        $this->mail((string)$user['email'], 'Password changed', 'user_changepass', ['username' => $user['username'], 'fullname' => $user['fullname']]);

        return $this->go($this->home());
    }

    /** Right after installation: the administrator's own password, name and mail address. */
    public function first(): ?Response
    {
        $this->title('First time login');
        $this->viewBuilder()->setLayout('admin');
        if ((int)$this->session()->read('firstLogin') !== 1 || (string)$this->person('id') !== '1' || $this->person('username') !== 'admin') {
            $this->signOut();

            return $this->refuse('Access denied.', '/wzusers/login');
        }
        if (!$this->wasSent()) {
            return null;
        }
        // Old behaviour kept: any password will do here, also none (bugs-found.json: first-password-empty).
        $given = (array)$this->sent('Wzuser');
        $password = $given['password'] ?? '';
        $user = ['password' => Password::hash(is_string($password) ? $password : '')] + $given;
        if (!$this->table(UsersTable::class)->change('1', $user, ['password', 'fullname', 'email'])) {
            $this->say('Failed to update profile. Please, try again.', 'danger');

            return null;
        }
        $this->session()->delete('firstLogin');

        return $this->done('Profile updated.', '/admin/index');
    }

    /** @return ?array<string, ?string> the person's row as it is stored now; null when somebody deleted it */
    private function ownRow(): ?array
    {
        $isAdministrator = $this->person('role') === 'admin';
        $this->viewBuilder()->setLayout($isAdministrator ? 'admin' : 'default');
        // Old behaviour kept: for others the way back ends in "Access denied" (bugs-found.json: profile-cancel-denied).
        $this->set('back', $isAdministrator ? '/admin/index' : '/wzusers/index');

        return $this->table(UsersTable::class)->row($this->person('id'));
    }

    private function accountGone(): Response
    {
        $this->signOut();

        return $this->refuse('User account not found.', '/wzusers/login');
    }

    /** Where people land after a change. */
    private function home(): string
    {
        return $this->person('role') === 'admin' ? '/admin/index' : '/dashboard/index';
    }
}
