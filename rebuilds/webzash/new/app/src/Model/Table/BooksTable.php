<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Books\OpenBooks;

/** A table inside the books that are open. */
abstract class BooksTable extends RecordTable
{
    /** Set once per request, by AppController, for rules that depend on the books' settings. */
    public static ?OpenBooks $books = null;

    public static function defaultConnectionName(): string
    {
        return 'books';
    }
}
