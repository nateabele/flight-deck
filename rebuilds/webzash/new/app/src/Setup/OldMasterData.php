<?php
declare(strict_types=1);

namespace App\Setup;

use Cake\Database\Connection;
use PDO;
use PDOException;

/** The master data of version 2.x, which kept it in one SQLite file, "webzash.sqlite". */
final readonly class OldMasterData
{
    /** table => column => whether it is written as a number. In the order the tables are filled. */
    private const array TABLES = [
        'wzaccounts' => [
            'id' => true, 'label' => false, 'db_datasource' => false, 'db_database' => false, 'db_host' => false, 'db_port' => true,
            'db_login' => false, 'db_password' => false, 'db_prefix' => false, 'db_persistent' => false, 'db_schema' => false,
            'db_unixsocket' => false, 'db_settings' => false, 'ssl_key' => false, 'ssl_cert' => false, 'ssl_ca' => false,
        ],
        'wzusers' => [
            'id' => true, 'username' => false, 'password' => false, 'fullname' => false, 'email' => false, 'timezone' => false,
            'role' => false, 'status' => true, 'verification_key' => false, 'email_verified' => true, 'admin_verified' => true,
            'retry_count' => true, 'all_accounts' => true,
        ],
        'wzsettings' => [
            'id' => true, 'sitename' => false, 'drcr_toby' => false, 'enable_logging' => true, 'row_count' => true,
            'user_registration' => true, 'admin_verification' => true, 'email_verification' => true, 'email_protocol' => false,
            'email_host' => false, 'email_port' => true, 'email_tls' => true, 'email_username' => false, 'email_password' => false,
            'email_from' => false,
        ],
        'wzuseraccounts' => ['id' => true, 'wzuser_id' => true, 'wzaccount_id' => true, 'role' => false],
    ];

    /** @param array<string, list<array<string, ?string>>> $rows table => rows */
    private function __construct(private array $rows)
    {
    }

    /** @throws SetupRefused when the file cannot be opened; a file with other contents is an error of the program */
    public static function read(string $path): self
    {
        try {
            $file = new PDO("sqlite:$path", options: [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
        } catch (PDOException) {
            throw new SetupRefused('Failed to open "webzash.sqlite".');
        }
        // All of it is read before anything is written, so a wrong file leaves no trace.
        $rows = [];
        foreach (self::TABLES as $table => $columns) {
            $rows[$table] = $file->query('SELECT ' . implode(', ', array_keys($columns)) . " FROM $table")->fetchAll(PDO::FETCH_ASSOC);
        }

        return new self($rows);
    }

    /**
     * Old behaviour kept: the values are put in the statement as they are, so a quote in a name or an
     * empty number stops the upgrade half way (bugs-found.json: upgrade-stops-at-quotes).
     */
    public function writeTo(Connection $master, string $prefix): void
    {
        foreach (self::TABLES as $table => $columns) {
            foreach ($this->rows[$table] as $row) {
                $values = [];
                foreach ($columns as $column => $isNumber) {
                    $values[] = $isNumber ? (string)$row[$column] : "'$row[$column]'";
                }
                $master->execute("INSERT INTO $prefix$table (" . implode(', ', array_keys($columns)) . ') VALUES (' . implode(',', $values) . ')');
            }
        }
    }
}
