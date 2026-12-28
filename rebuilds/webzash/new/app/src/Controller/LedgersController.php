<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountLedger;
use App\Books\AccountTree;
use App\Books\Balances;
use App\Books\Money;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\LedgersTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** Ledgers of the chart of accounts, and what one stands at. */
final class LedgersController extends AppController
{
    protected const string HOME = '/accounts/show';
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];

    // Old behaviour kept: the balance beside an entry's line, 'cl', is for administrators only
    // (bugs-found.json: balance-lookup-admin-only).
    protected const array NEEDS = ['add' => 'add ledger', 'edit' => 'edit ledger', 'delete' => 'delete ledger'];

    public function index(): Response
    {
        return $this->go(self::HOME);
    }

    public function add(): ?Response
    {
        $this->title('Add Account Ledger');
        $this->set('parents', AccountTree::groupChoices());
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        if ($this->sent() === []) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        $ledger = $this->ledger();
        if ($this->hasTooManyPlaces($ledger)) {
            return null;
        }
        $added = $this->together(fn(): bool => $this->table(LedgersTable::class)->add($ledger) !== null
            && $this->logEvent('Added Ledger : ' . $ledger['name']) !== null);
        if (!$added) {
            $this->say('Failed to create account ledger. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Account ledger \"{$ledger['name']}\" created.", self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit Account Ledger');
        $ledgers = $this->table(LedgersTable::class);
        if (empty($id)) {
            return $this->refuse('Account ledger not specified.', self::HOME);
        }
        $row = $ledgers->row($id);
        if ($row === null) {
            return $this->refuse('Account ledger not found.', self::HOME);
        }
        $this->set('parents', AccountTree::groupChoices());
        if (!$this->wasSent()) {
            $this->fill('Ledger', $row);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }
        $ledger = $this->ledger();
        if ($this->hasTooManyPlaces($ledger)) {
            return null;
        }
        $changed = $this->together(fn(): bool => $ledgers->change($id, $ledger) && $this->logEvent('Edited Ledger : ' . $ledger['name']) !== null);
        if (!$changed) {
            $this->say('Failed to update account ledger. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Account ledger \"{$ledger['name']}\" updated.", self::HOME);
    }

    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        $ledgers = $this->table(LedgersTable::class);
        if (empty($id)) {
            return $this->refuse('Account ledger not specified.', self::HOME);
        }
        $ledger = $ledgers->row($id);
        if ($ledger === null) {
            return $this->refuse('Account ledger not found.', self::HOME);
        }
        if ($this->table(EntryitemsTable::class)->find()->where(['ledger_id' => $id])->count() > 0) {
            return $this->refuse('Account ledger cannot not be deleted since it has one or more entries still present.', self::HOME);
        }
        $this->together(function () use ($ledgers, $id, $ledger): void {
            $ledgers->remove($id);
            $this->logEvent('Deleted Ledger : ' . $ledger['name']);
        });

        return $this->done("Account ledger \"{$ledger['name']}\" deleted.", self::HOME);
    }

    /**
     * What a ledger stands at, for the form of an entry: {"cl":{"dc":"D","amount":"51.88","status":"ok"}}.
     * The status is 'neg' for a bank or cash account that is overdrawn; an amount of nothing is 0.
     */
    public function cl(): Response
    {
        $id = (int)$this->getRequest()->getQuery('id');
        $row = $id === 0 ? null : $this->table(LedgersTable::class)->row($id);
        $answer = ['dc' => '', 'amount' => ''];
        if ($row !== null) {
            $balance = new Balances($this->books->money)->closing($id)->balance;
            $answer = [
                'dc' => $balance->dc,
                'amount' => $this->books->money->isZero($balance->amount) ? 0 : $balance->amount,
                'status' => new AccountLedger($row)->isBankOrCash && $balance->dc === 'C' ? 'neg' : 'ok',
            ];
        }

        return $this->getResponse()->withStringBody((string)json_encode(['cl' => $answer]));
    }

    /**
     * The ledger as it was sent, which the form then shows. No code is stored as none, because
     * codes must differ, and no opening balance is nothing.
     *
     * @return array<string, mixed>
     */
    private function ledger(): array
    {
        $ledger = (array)$this->sent('Ledger');
        unset($ledger['id']);
        $code = $ledger['code'] ?? '';
        $ledger = [
            'code' => is_scalar($code) && (string)$code !== '' ? $code : null,
            'op_balance' => empty($ledger['op_balance']) ? '0' : $ledger['op_balance'],
        ] + $ledger;
        $this->fill('Ledger', $ledger);

        return $ledger;
    }

    /** @param array<string, mixed> $ledger */
    private function hasTooManyPlaces(array $ledger): bool
    {
        $places = $this->books->money->places;
        if (!is_scalar($ledger['op_balance']) || Money::typedPlaces((string)$ledger['op_balance']) <= $places) {
            return false;
        }
        $this->say("Invalid amount specified. Maximum $places decimal places allowed.", 'danger');

        return true;
    }
}
