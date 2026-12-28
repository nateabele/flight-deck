<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\AccountTree;
use App\Books\EntryForm;
use App\Books\EntryLines;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntryitemsTable;
use App\Model\Table\EntrytypesTable;
use App\Model\Table\TagsTable;
use Cake\Http\Exception\InternalErrorException;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** Writing entries: a form with as many lines as people want. */
final class EntryFormsController extends AppController
{
    protected const string HOME = '/entries/index';
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];
    protected const array NEEDS = ['add' => 'add entry', 'edit' => 'edit entry', 'delete' => 'delete entry', 'addrow' => 'add entry'];
    protected const array FREE_FIELDS = ['Entryitem'];

    /** An entry type that wants a bank or cash ledger on the credit side starts with that side. */
    private const string BANK_ON_CREDIT = '3';

    /** @var array<string, ?string> the row of the entry type the address names */
    private array $type = [];

    public function add(?string $label = null): ?Response
    {
        $wrong = $this->findType($label);
        if ($wrong !== null) {
            return $wrong;
        }
        $this->title("Add {$this->type['name']} Entry");
        $first = $this->type['restriction_bankcash'] === self::BANK_ON_CREDIT ? ['C', 'D'] : ['D', 'C'];
        $isSent = $this->getRequest()->is('post');
        $this->showForm($isSent ? $this->sentLines() : array_map(fn(string $side): array => ['dc' => $side], [...$first, 'D', 'D', 'D']));
        if (!$isSent) {
            return null;
        }

        return $this->store(null);
    }

    public function edit(?string $label = null, ?string $id = null): ?Response
    {
        $wrong = $this->findType($label);
        if ($wrong !== null) {
            return $wrong;
        }
        $this->title("Edit {$this->type['name']} Entry");
        if (empty($id)) {
            return $this->refuse('Entry not specified.', self::HOME);
        }
        $entry = $this->table(EntriesTable::class)->row($id);
        if ($entry === null) {
            return $this->refuse('Entry not found.', self::HOME);
        }
        if ($this->wasSent()) {
            if ($this->sent() !== [] && $this->books->locked) {
                return $this->refuse(self::LOCKED, self::HOME);
            }
            $this->showForm($this->sentLines(), $id);

            return $this->store($id);
        }
        // A form sent with another method (PATCH, DELETE) counts for nothing.
        $this->setRequest($this->getRequest()->withParsedBody([]));
        $entry['date'] = $this->books->dates->fromSql($entry['date']);
        $this->fill('Entry', $entry);
        $this->showForm([...array_map(fn(array $item): array => [
            'dc' => $item['dc'],
            'ledger_id' => $item['ledger_id'],
            $item['dc'] === 'D' ? 'dr_amount' : 'cr_amount' => $item['amount'],
        ], new EntryLines(false)->itemsOf($id)), ['dc' => 'D'], ['dc' => 'D'], ['dc' => 'D']], $id);

        return null;
    }

    public function delete(?string $label = null, ?string $id = null): Response
    {
        $wrong = $this->findType($label);
        if ($wrong !== null) {
            return $wrong;
        }
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        if (empty($id)) {
            return $this->refuse('Entry not specified.', self::HOME);
        }
        $entries = $this->table(EntriesTable::class);
        $entry = $entries->row($id);
        if ($entry === null) {
            return $this->refuse('Entry not found.', self::HOME);
        }
        // Old behaviour kept: named by the type in the address, whatever type the entry has
        // (bugs-found.json: entry-changes-type).
        $number = new EntryForm($this->books, $this->type)->numberOf($entry);
        $deleted = $this->together(function () use ($entries, $id, $number): bool {
            $this->table(EntryitemsTable::class)->deleteQuery()->where(['entry_id' => $id])->execute();

            return $entries->remove($id) && $this->logEvent("Deleted {$this->type['name']} entry numbered $number") !== null;
        });
        if (!$deleted) {
            return $this->refuse('Failed to delete entry. Please, try again.', '/entries/show/' . rawurlencode((string)$this->type['label']));
        }

        // Back to the list the button was on, at its first page.
        $from = $this->getRequest()->getHeaderLine('Referer') ?: '/';

        return $this->done(
            "{$this->type['name']} entry numbered \"$number\" deleted.",
            str_contains($from, '/entries/view') ? self::HOME : (string)preg_replace('/\/page:(\d+)/', '', $from),
        );
    }

    /**
     * Old behaviour kept: a line refused is refused once as adding and once as editing, and says so
     * twice (bugs-found.json: refused-line-said-twice).
     */
    protected function may(string $deed): bool
    {
        $may = parent::may($deed);
        if (!$may && $this->pageName() === 'addrow') {
            $this->say('Access denied.', 'danger');
        }

        return $may;
    }

    /** One more line for the form, asked for by its script. $rule is what the entry type asks of its ledgers. */
    public function addrow(?string $rule = null): void
    {
        if ($rule === null) {
            throw new InternalErrorException('No rule for the ledgers.');
        }
        $this->viewBuilder()->setLayout('ajax');
        $this->setChoices(is_numeric($rule) && (float)$rule !== floor((float)$rule) ? 0 : (int)$rule);
        // Lines need a number of their own; a large one never meets those the form starts with.
        $this->set('row', random_int(1_000_000_000, 9_999_999_999));
    }

    private function findType(?string $label): ?Response
    {
        if (empty($label)) {
            return $this->refuse('Entry type not specified.', self::HOME);
        }
        $type = $this->table(EntrytypesTable::class)->find()->where(['label' => $label])->first();
        if ($type === null) {
            return $this->refuse('Entry type not found.', self::HOME);
        }
        $this->type = $type;

        return null;
    }

    /** @return array<int|string, array<string, mixed>> the lines of the sent form */
    private function sentLines(): array
    {
        $lines = $this->sent('Entryitem');

        return is_array($lines) ? array_map($this->lineOf(...), $lines) : [];
    }

    /**
     * Old behaviour kept: plain text sent for a line has its first character as side and as ledger
     * (bugs-found.json: entry-line-as-text).
     *
     * @return array<string, mixed>
     */
    private function lineOf(mixed $line): array
    {
        return is_array($line) ? $line : ['dc' => substr((string)$line, 0, 1), 'ledger_id' => substr((string)$line, 0, 1)];
    }

    /** @param array<int|string, array<string, mixed>> $lines @param ?string $id null for a new entry */
    private function showForm(array $lines, ?string $id = null): void
    {
        $this->setChoices((int)$this->type['restriction_bankcash']);
        $this->set([
            'lines' => $lines,
            'type' => $this->type,
            'affixes' => $this->books->entryTypes[$this->type['id']],
            'tags' => $this->table(TagsTable::class)->choices(),
            // Old behaviour kept: a new entry's line sent back without a side offers "Dr" and "Cr",
            // also where the site says "By" and "To" (bugs-found.json: empty-side-words).
            'sidesWhenEmpty' => $id === null ? new EntryLines(false)->choices() : $this->entryLines()->choices(),
        ]);
    }

    private function setChoices(int $rule): void
    {
        $ledgers = AccountTree::ledgerChoices($rule);
        $this->set([
            'ledgers' => $ledgers,
            'closed' => AccountTree::closed($ledgers),
            'sides' => $this->entryLines()->choices(),
            'sidesTitle' => $this->entryLines()->sides(),
        ]);
    }

    /** @param ?string $id null for a new entry */
    private function store(?string $id): ?Response
    {
        $form = new EntryForm($this->books, $this->type);
        $problem = $this->sent() === [] ? 'No data. Please, try again.' : $form->check(['Entryitem' => $this->sentLines()] + $this->sent(), $id === null);
        $done = $id === null ? 'Added' : 'Edited';
        if ($problem === null && !$this->together(fn(): bool => $form->store($id)
            && $this->logEvent("$done {$this->type['name']} entry numbered $form->number") !== null)) {
            $problem = $form->problem;
        }
        if ($problem !== null) {
            $this->say($problem, 'danger');

            return null;
        }

        return $this->done("{$this->type['name']} entry numbered \"$form->number\" " . ($id === null ? 'created.' : 'updated.'), self::HOME);
    }
}
