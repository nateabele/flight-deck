<?php
declare(strict_types=1);

namespace App\Books;

use App\Model\Table\AccountsTable;
use App\Model\Table\EntrytypesTable;
use App\Model\Table\SettingsTable;
use Cake\Database\Connection;
use Cake\Database\Driver\Mysql;
use Cake\Database\Driver\Postgres;
use Cake\Datasource\ConnectionManager;
use Cake\Http\Session;
use Cake\ORM\TableRegistry;
use InvalidArgumentException;
use PDO;
use Throwable;

/**
 * Opens the books a person chose: connects to their database under the connection name 'books'
 * and checks that they can be used with this version. The choice lives in the session as
 * 'books.id' and 'books.role'.
 */
final class BookKeeper
{
    private const int VERSION = 6;
    private const array DRIVERS = ['Database/Mysql' => Mysql::class, 'Database/Postgres' => Postgres::class];

    public function __construct(private readonly Session $session)
    {
    }

    /**
     * @throws BooksRefused
     * @return ?OpenBooks null when the books are gone or their database does not answer; the
     *   page then deals with having no books.
     */
    public function open(): ?OpenBooks
    {
        $id = $this->session->read('books.id');
        if (empty($id)) {
            throw new BooksRefused('Please choose a account.', close: false);
        }
        $account = TableRegistry::getTableLocator()->get(AccountsTable::class)->row($id);
        if ($account === null) {
            $this->close();

            return null;
        }
        try {
            self::connect(self::connectionConfig($account));
            ConnectionManager::get('books')->getDriver()->connect();
        } catch (Throwable) {
            $this->close();
            $this->session->write('books.failed', true);

            return null;
        }
        try {
            return $this->read();
        } catch (BooksRefused $refused) {
            if ($refused->close) {
                $this->close();
            }
            throw $refused;
        }
    }

    public function close(): void
    {
        $this->session->delete('books.id');
        $this->session->delete('books.role');
    }

    private function read(): OpenBooks
    {
        $tables = TableRegistry::getTableLocator();
        try {
            $settings = $tables->get(SettingsTable::class)->row(1);
        } catch (Throwable) {
            throw new BooksRefused('Settings table is missing. Please check whether this is a valid account database.');
        }
        if ($settings === null) {
            throw new BooksRefused('Account settings not found. Please check if the database settings are correct.');
        }
        $version = (int)$settings['database_version'];
        if ($version < 5) {
            throw new BooksRefused('You are connecting to a database which belongs to older version of this application. Please check the Wiki in the help section on how to upgrade your database.');
        }
        if ($version === 5) {
            if ($this->session->read('books.role') === 'admin') {
                throw new BooksRefused('You need to update the account database before activating this account.', '/wzaccounts/update', close: false);
            }
            throw new BooksRefused('You need to update the account database before activating this account. Kindly contact the site administrator to update the account database.');
        }
        if ($version > self::VERSION) {
            throw new BooksRefused('You are connecting to a database which belongs to newer version of this application. Please upgrade this application before you can connect to the database.');
        }
        if (!in_array((int)$settings['decimal_places'], [2, 3], true)) {
            throw new BooksRefused('Decimal places should be set to 2 or 3 in account settings.');
        }
        try {
            $types = $tables->get(EntrytypesTable::class)->find()->all()->indexBy('id')->toArray();
        } catch (Throwable) {
            throw new BooksRefused('Entry types table is missing. Please check whether this is a valid account database.');
        }

        return new OpenBooks($settings, $types);
    }

    /** Makes $config the connection 'books' for the rest of this request. */
    public static function connect(array $config, string $name = 'books'): void
    {
        ConnectionManager::drop($name);
        ConnectionManager::setConfig($name, $config);
    }

    /**
     * @param array<string, ?string> $account a row of the master list of books
     * @return array<string, mixed>
     */
    public static function connectionConfig(array $account): array
    {
        $driver = self::DRIVERS[(string)$account['db_datasource']] ?? throw new InvalidArgumentException('No such kind of database here.');
        $postgres = $driver === Postgres::class;

        // Old behaviour kept: a stored unix socket is never used, the books are reached by host and
        // port (bugs-found.json: unix-socket-ignored).
        return [
            'className' => Connection::class,
            'driver' => $driver,
            'host' => $account['db_host'],
            'port' => $account['db_port'],
            'username' => $account['db_login'],
            'password' => $account['db_password'],
            'database' => $account['db_database'],
            'prefix' => (string)$account['db_prefix'],
            'encoding' => $postgres ? 'utf8' : 'utf8mb4',
            'persistent' => (int)$account['db_persistent'] === 1,
            'schema' => ($account['db_schema'] ?? '') ?: 'public',
            'quoteIdentifiers' => true,
            // Every value as text, as in the master database (config/app.php).
            'flags' => [PDO::ATTR_STRINGIFY_FETCHES => true],
            'cacheMetadata' => false,
            'log' => false,
            'flags' => [PDO::ATTR_STRINGIFY_FETCHES => true],
        ];
    }
}
