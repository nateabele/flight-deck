<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\AccountsTable;
use App\Setup\Installer;
use App\Setup\OldMasterData;
use App\Setup\SetupRefused;
use Cake\Core\Configure;
use Cake\Http\Exception\InternalErrorException;
use Cake\Http\Response;
use Closure;
use Psr\Http\Message\UploadedFileInterface;

/** First installation, and the upgrade from version 2.x. Open to everybody until it is done once. */
final class SetupController extends AppController
{
    protected const bool USES_BOOKS = false;
    protected const string LAYOUT = 'setup';
    protected const array OPEN = ['index', 'install', 'upgrade'];

    /** The connection's fields are checked like those of a set of books, in the same order. */
    private const array CHECKED = [
        'db_datasource', 'db_database', 'db_host', 'db_port', 'db_login', 'db_password', 'db_prefix', 'db_persistent', 'db_schema',
    ];

    /** There may be no master database yet, and these pages are where people without one are sent. */
    protected function openMaster(): ?Response
    {
        return null;
    }

    public function index(): ?Response
    {
        $this->title('Welcome to ' . $this->programName() . ' Installer');

        return $this->refuseWhenDone();
    }

    public function install(): ?Response
    {
        $this->title('Welcome to ' . $this->programName() . ' Installer');

        return $this->setUp(function (Installer $installer, array $form): void {
            $installer->install($form);
        });
    }

    public function upgrade(): ?Response
    {
        $this->title('Upgrade to ' . $this->programName());

        return $this->setUp(function (Installer $installer, array $form): void {
            $file = $this->sent('Wzsetup.old_sqlite');
            if (!$file instanceof UploadedFileInterface || empty($file->getClientFilename())) {
                throw new SetupRefused('Old version 2.x master data file named "webzash.sqlite" cannot be empty.');
            }
            // Without a path (the file was too large, say) an empty file is read, which fails.
            $path = $file->getError() === UPLOAD_ERR_OK ? (string)$file->getStream()->getMetadata('uri') : '';
            $installer->upgrade($form, OldMasterData::read($path));
        });
    }

    /**
     * Old behaviour kept: a helper of the old program had an address by accident. It leads visitors to
     * the login, people without rights back, and administrators to an error page.
     */
    public function checkOkToInstall(): never
    {
        throw new InternalErrorException('This address shows nothing.');
    }

    /** @param Closure(Installer, array<string, mixed>): void $work */
    private function setUp(Closure $work): ?Response
    {
        $installer = new Installer();
        if (!$installer->canSave()) {
            $this->say('Error ! The "app/Config" folder is not writable.', 'danger');
        }
        $away = $this->refuseWhenDone();
        if ($away !== null || !$this->wasSent()) {
            return $away;
        }
        try {
            $work($installer, $this->checkedForm());
        } catch (SetupRefused $refused) {
            foreach ($refused->reasons as $reason) {
                $this->say($reason, 'danger');
            }

            return null;
        }

        return $this->done('Setup completed successfully.', '/wzusers/login');
    }

    /** @return array<string, mixed> */
    private function checkedForm(): array
    {
        $form = (array)$this->sent('Wzsetup') + array_fill_keys(self::CHECKED, null);
        $form['db_persistent'] = (int)((float)(string)$form['db_persistent'] === 1.0);
        if ($form['db_datasource'] === 'Database/Mysql' && (string)$form['db_schema'] !== '') {
            throw new SetupRefused('Database schema should be empty for MySQL since it is not supported.');
        }
        $accounts = $this->table(AccountsTable::class);
        if (!$accounts->check($form, only: self::CHECKED)) {
            $this->set('errors', $accounts->errors);

            throw new SetupRefused(array_first($accounts->errors));
        }

        return $form;
    }

    private function refuseWhenDone(): ?Response
    {
        return Installer::isDone()
            ? $this->refuse('Application already installed. Please contact your administrator.', '/wzusers/login')
            : null;
    }

    private function programName(): string
    {
        return Configure::read('Webzash.name') . ' v' . Configure::read('Webzash.version');
    }
}
