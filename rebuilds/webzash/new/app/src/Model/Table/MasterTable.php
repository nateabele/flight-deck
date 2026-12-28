<?php
declare(strict_types=1);

namespace App\Model\Table;

/** A table of the master database: users, the list of books, site settings. */
abstract class MasterTable extends RecordTable
{
    public static function defaultConnectionName(): string
    {
        return 'master';
    }
}
