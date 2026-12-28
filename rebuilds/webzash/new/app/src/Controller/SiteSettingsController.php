<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\SiteSettingsTable;
use Cake\Http\Response;

/** Settings of the whole site, and what it runs on. */
final class SiteSettingsController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'admin';
    protected const array NEEDS = ['index' => self::ADMINISTRATOR, 'edit' => self::ADMINISTRATOR, 'sysinfo' => self::ADMINISTRATOR];

    /** The table holds one row, with this number. */
    private const string ONLY = '1';

    public function index(): Response
    {
        return $this->go('/wzsettings/edit');
    }

    public function edit(): ?Response
    {
        $this->title('Edit General Settings');
        $settings = $this->table(SiteSettingsTable::class);
        $row = $settings->row(self::ONLY);
        if (!$this->wasSent()) {
            $this->fill('Wzsetting', $row ?? []);

            return null;
        }
        $changes = (array)$this->sent('Wzsetting');
        unset($changes['id']);
        if (empty($changes['email_port'])) {
            $changes['email_port'] = '0';
        }
        if ($row === null) {
            $changes['id'] = self::ONLY;
        }
        $saved = $this->together(fn(): bool => $row === null
            ? $settings->add($changes) !== null
            : $settings->change(self::ONLY, $changes), 'master');
        if (!$saved) {
            $this->fill('Wzsetting', $changes);
            $this->say('Failed to update settings. Please, try again.', 'danger');

            return null;
        }

        return $this->done('Settings updated. Please relogin for the new settings to take effect.', '/admin/index');
    }

    public function sysinfo(): void
    {
        $this->title('System Information');
        $this->actions(['Back' => '/admin/index']);
    }
}
