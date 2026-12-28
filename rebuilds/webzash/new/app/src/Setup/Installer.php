<?php
declare(strict_types=1);

namespace App\Setup;

use App\Books\BookKeeper;
use Cake\Core\Configure;
use Cake\Database\Connection;
use Cake\Datasource\ConnectionManager;
use Closure;
use Throwable;

/**
 * Makes the master database and writes down how to reach it. The settings go to the file named by
 * Webzash.masterFile, which config/app.php reads on every request.
 */
final class Installer
{
    private const string MYSQL = 'Database/Mysql';
    private const string POSTGRES = 'Database/Postgres';
    private const array TABLES = ['wzaccounts', 'wzusers', 'wzsettings', 'wzuseraccounts'];

    /** What the settings file holds; the rest of the connection is the same everywhere. */
    private const array SAVED = ['driver', 'host', 'port', 'username', 'password', 'database', 'schema', 'prefix', 'persistent'];

    private readonly string $file;

    public function __construct()
    {
        $this->file = Configure::read('Webzash.masterFile');
    }

    /**
     * Whether there is a master database that answers.
     *
     * Old behaviour kept: while an installed site's database is down, anybody may install it anew
     * (bugs-found.json: setup-open-when-database-down).
     */
    public static function isDone(): bool
    {
        if (!Configure::read('Webzash.masterReady')) {
            return false;
        }
        try {
            ConnectionManager::get('master')->getDriver()->connect();
        } catch (Throwable) {
            return false;
        }

        return true;
    }

    public function canSave(): bool
    {
        return is_writable(dirname($this->file));
    }

    /**
     * An empty master database with one person, "admin", who has no password yet.
     *
     * @param array<string, mixed> $form the checked fields db_...
     * @throws SetupRefused
     */
    public function install(array $form): void
    {
        // Old behaviour kept: the prefix is not quoted here although it was for making the tables, so one
        // with a dash leaves tables without a person (bugs-found.json: setup-prefix-not-quoted).
        $this->setUp($form, fn(Connection $master, string $prefix) => $master->execute(
            "INSERT INTO {$prefix}wzusers (id, username, password, fullname, email, timezone, role, status, verification_key, email_verified, admin_verified, retry_count, all_accounts, default_account)"
            . " VALUES (1, 'admin', '', 'Administrator', '', 'UTC', 'admin', 1, '', 1, 1, 0, 1, 0)",
        ));
    }

    /**
     * A master database with what version 2.x had stored.
     *
     * @param array<string, mixed> $form
     * @throws SetupRefused
     */
    public function upgrade(array $form, OldMasterData $old): void
    {
        $this->setUp($form, $old->writeTo(...));
    }

    /** @param Closure(Connection, string): mixed $fill */
    private function setUp(array $form, Closure $fill): void
    {
        $kind = (string)$form['db_datasource'];
        $prefix = (string)$form['db_prefix'];
        $config = ['encoding' => 'utf8'] + BookKeeper::connectionConfig($form);
        $master = $this->connect($kind, $config);
        if ($kind === self::MYSQL) {
            $this->refuseTakenNames($master, $prefix, (string)$form['db_database']);
        }
        $this->makeTables($master, $kind, $prefix, (string)$form['db_schema']);
        $fill($master, $prefix);
        if ($kind === self::POSTGRES) {
            // Rows that came with their id do not move the counter that numbers new ones.
            foreach (self::TABLES as $table) {
                $master->execute("SELECT setval((SELECT pg_get_serial_sequence('$prefix$table', 'id')), (SELECT MAX(id) FROM $prefix$table))");
            }
        }
        $this->save($config);
    }

    /** @param array<string, mixed> $config */
    private function connect(string $kind, array $config): Connection
    {
        try {
            if ($kind !== self::MYSQL && $kind !== self::POSTGRES) {
                throw new SetupRefused();
            }
            BookKeeper::connect($config, 'setup');
            $master = ConnectionManager::get('setup');
            assert($master instanceof Connection);
            $master->getDriver()->connect();
        } catch (Throwable) {
            throw new SetupRefused('Cound not connect to database. Please, check your database settings.');
        }

        return $master;
    }

    private function refuseTakenNames(Connection $master, string $prefix, string $database): void
    {
        $new = array_map(fn(string $table): string => $prefix . $table, self::TABLES);
        $problems = [];
        foreach ($master->execute('SHOW TABLES')->fetchAll('num') as [$name]) {
            // Old behaviour kept: a prefix with capitals is never found here; making the tables fails
            // instead (bugs-found.json: setup-prefix-capitals).
            if (in_array(strtolower($name), $new, true)) {
                $problems[] = "Table with the same name as \"$name\" already existsin the \"$database\" database. Please use another database or use a different prefix.";
            }
        }
        if ($problems !== []) {
            throw new SetupRefused(...$problems);
        }
    }

    /**
     * Old behaviour kept: when one table cannot be made, the ones before it stay, and the next attempt
     * is refused because of them (bugs-found.json: setup-leaves-tables).
     */
    private function makeTables(Connection $master, string $kind, string $prefix, string $schema): void
    {
        $sql = file_get_contents(CONFIG . 'schema/' . ($kind === self::POSTGRES ? 'master.postgres.sql' : 'master.sql'));
        $sql = strtr($sql, ['%_PREFIX_%' => $prefix, '%_SCHEMA_%' => $schema === '' ? '' : "$schema."]);
        try {
            foreach (array_filter(array_map(trim(...), explode(';', $sql))) as $statement) {
                $master->execute($statement);
            }
        } catch (Throwable) {
            throw new SetupRefused('Oh Snap ! Something went wrong while creating the database tables. Please check your settings and try again.');
        }
    }

    /** @param array<string, mixed> $config */
    private function save(array $config): void
    {
        $settings = array_intersect_key($config, array_flip(self::SAVED));
        $code = "<?php\n// The master database. Written by the setup pages.\nreturn " . var_export($settings, true) . ";\n";
        // For the web server alone, also in the moment before it is filled: it holds the password.
        $mask = umask(0077);
        $written = @file_put_contents($this->file, $code);
        umask($mask);
        if ($written === false) {
            throw new SetupRefused('Failed to write database settings to "app/Config/webzash.php". You will have to manually create the file with the necessary database settings.');
        }
        if (function_exists('opcache_invalidate')) {
            opcache_invalidate($this->file, true);
        }
    }
}
