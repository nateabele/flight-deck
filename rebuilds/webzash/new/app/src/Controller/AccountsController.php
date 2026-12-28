<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Books\Balances;
use Cake\Http\Response;

/** The chart of accounts. */
final class AccountsController extends AppController
{
    protected const array NEEDS = ['show' => 'view accounts chart'];

    public function index(): Response
    {
        return $this->go('/accounts/show');
    }

    public function show(): void
    {
        $this->title('Chart Of Accounts');
        $this->actions(['Add Group' => '/groups/add', 'Add Ledger' => '/ledgers/add']);
        $money = $this->books->money;
        $this->set([
            'chart' => AccountTree::withBalances($money),
            'difference' => new Balances($money)->openingDifference(),
        ]);
    }
}
