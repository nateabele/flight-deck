<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\LogsTable;
use Cake\Http\Response;

/** What was done in the open books, and by whom. */
final class LogsController extends AppController
{
    protected const string HOME = '/logs/index';
    protected const array CLOSED_WHEN_LOCKED = ['clear'];
    protected const array NEEDS = ['index' => 'view log', 'clear' => 'clear log'];

    private const int PER_PAGE = 50;

    public function index(): void
    {
        $this->title('Logs');
        $this->actions(['Clear Logs' => '/logs/clear', 'Back' => '/dashboard/index']);
        $this->listing($this->table(LogsTable::class)->find(), ['Log.date' => 'asc'], self::PER_PAGE);
    }

    /**
     * Old behaviour kept: opening this address clears the log, without a question and without a
     * trace of who did it (bugs-found.json: logs-cleared-by-link).
     */
    public function clear(): Response
    {
        $this->table(LogsTable::class)->deleteAll([]);

        return $this->done('Logs cleared.', '/dashboard/index');
    }
}
