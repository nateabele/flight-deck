<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\Dates;
use App\Model\Table\EntriesTable;
use App\Model\Table\SettingsTable;
use Cake\Http\Response;

/** The settings of the open books. */
final class SettingsController extends AppController
{
    protected const string HOME = '/settings/index';
    protected const array UNCHECKED = ['email'];
    protected const array NEEDS = [
        'index' => 'change account settings',
        'account' => 'change account settings',
        'email' => 'change account settings',
        'printer' => 'change account settings',
        'lock' => 'change account settings',
        'backup' => 'backup account',
    ];

    private const array ACCOUNT = ['name', 'address', 'email', 'fy_start', 'fy_end', 'currency_symbol', 'currency_format', 'date_format'];
    private const array EMAIL = [
        'email_use_default', 'email_protocol', 'email_host', 'email_port', 'email_tls', 'email_username', 'email_password', 'email_from',
    ];
    private const array PRINTER = [
        'print_paper_height', 'print_paper_width', 'print_margin_top', 'print_margin_bottom', 'print_margin_left', 'print_margin_right',
        'print_orientation', 'print_page_format',
    ];

    public function index(): void
    {
        $this->title('Settings');
    }

    public function backup(): void
    {
        $this->title('Settings');
    }

    public function account(): ?Response
    {
        $this->title('Account Settings');
        if (!$this->wasSent()) {
            $dates = $this->books->dates;
            $this->fill('Setting', [
                'fy_start' => $dates->fromSql($this->books->yearStart), 'fy_end' => $dates->fromSql($this->books->yearEnd),
            ] + $this->books->settings);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }

        $form = $this->settingsSent();
        $year = ['fy_start' => Dates::toSql($form['fy_start']), 'fy_end' => Dates::toSql($form['fy_end'])];
        // Old behaviour kept: an end that is no date counts every entry as beyond it (bugs-found.json: year-end-no-date).
        $beyond = $this->table(EntriesTable::class)->find()
            ->where(['OR' => ['date <' => (string)$year['fy_start'], 'date >' => (string)$year['fy_end']]])->count();
        if ($beyond > 0) {
            $this->say("Failed to update account setting since there are $beyond entries beyond the selected financial year start and end dates.", 'danger');

            return null;
        }
        // Where one of the two is no date the comparison is one of true and false; the rules then name the field.
        if (strtotime($form['fy_start'] . ' 00:00:00') >= strtotime($form['fy_end'] . ' 00:00:00')) {
            $this->say('Failed to update account setting since financial year end should be after financial year start.', 'danger');

            return null;
        }

        // Old behaviour kept: a currency symbol longer than its column is an error of the database (bugs-found.json: currency-symbol-too-long).
        return $this->save($year + $form, self::ACCOUNT, 'account');
    }

    public function email(): ?Response
    {
        $this->title('Email Settings');
        if (!$this->wasSent()) {
            $this->fill('Setting', $this->books->settings);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }

        $form = $this->settingsSent();
        if (empty($form['email_port'])) {
            $form['email_port'] = '0';
            $this->fill('Setting', $form);
        }

        // With the site's mail settings the others stay as they were.
        $default = $form['email_use_default'] ?? null;

        return $this->save($form, is_scalar($default) && (float)$default === 1.0 ? ['email_use_default'] : self::EMAIL, 'email');
    }

    public function printer(): ?Response
    {
        $this->title('Printer Settings');
        if (!$this->wasSent()) {
            $this->fill('Setting', $this->books->settings);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }

        return $this->save($this->settingsSent(), self::PRINTER, 'printer');
    }

    public function lock(): ?Response
    {
        $this->title('Lock Account');
        $this->set('locked', !empty($this->books->settings['account_locked']));
        if (!$this->wasSent()) {
            $this->fill('Setting', $this->books->settings);

            return null;
        }

        $form = $this->settingsSent();
        // "01" is as good as "1"; "1 " is refused below, as unlocking.
        $wanted = (string)$form['account_locked'];
        $word = $wanted == '1' && $wanted === rtrim($wanted) ? 'lock' : 'unlock';
        if ($this->store($form, ['account_locked'], "Account {$word}ed")) {
            return $this->done("Account {$word}ed.", self::HOME);
        }
        $this->say("Failed to $word account. Please, try again.", 'danger');

        return null;
    }

    /** @param array<string, mixed> $form @param list<string> $fields */
    private function save(array $form, array $fields, string $which): ?Response
    {
        if ($this->store($form, $fields, "Updated $which settings")) {
            return $this->done(ucfirst($which) . ' settings updated.', self::HOME);
        }
        $this->say("Failed to update $which settings. Please, try again.", 'danger');

        return null;
    }

    /** @param array<string, mixed> $form @param list<string> $fields */
    private function store(array $form, array $fields, string $event): bool
    {
        return $this->together(function () use ($form, $fields, $event): bool {
            if (!$this->table(SettingsTable::class)->change(1, $form, $fields)) {
                return false;
            }
            $this->logEvent($event);

            return true;
        });
    }

    /** What the form sent. An id is left out, there is only one row of settings. @return array<string, mixed> */
    private function settingsSent(): array
    {
        $form = $this->sent('Setting') ?? [];
        unset($form['id']);
        $this->fill('Setting', $form);

        return $form;
    }
}
