<?php
declare(strict_types=1);

namespace App\Controller;

use App\Http\Address;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntrytypesTable;
use App\Model\Table\TagsTable;
use Cake\Http\Response;

/** The list of entries and one entry to read. Writing them is in EntryFormsController, copies in EntryCopiesController. */
final class EntriesController extends AppController
{
    protected const string HOME = '/entries/index';
    protected const array NEEDS = ['index' => 'view entry', 'view' => 'view entry'];

    /** The form on a page with entries is the same as on the page that writes them, where scripts add rows. */
    protected const array FREE_FIELDS = ['Entryitem'];

    public function index(): ?Response
    {
        $this->title('List Of Entries');
        $entries = $this->table(EntriesTable::class);
        $query = $entries->find();

        $show = $this->named('show');
        if ($show !== null) {
            $type = $this->typeLabelled($show);
            if ($type === null) {
                return $this->refuse('Entry type not found. Showing all entries.', self::HOME);
            }
            $query->where([$entries->aliasField('entrytype_id') => $type['id']]);
        }
        $tag = $this->named('tag');
        if ($tag !== null) {
            $column = $entries->aliasField('tag_id');
            // "tag:" with nothing behind it means the entries without a tag.
            $query->where(match (true) {
                is_array($tag) => ["$column IN" => $tag],
                $tag === '' => ["$column IS" => null],
                default => [$column => $tag],
            });
        }

        if ($this->getRequest()->is('post')) {
            $chosen = $this->sent('Entry.show');

            return $this->go(Address::to(self::HOME, empty($chosen) ? [] : ['show' => $chosen]));
        }

        $this->fill('Entry', ['show' => empty($show) ? '0' : $show]);
        $this->listing($query, ['Entry.date' => 'desc']);
        $this->set(['tags' => $this->table(TagsTable::class)->byId(), 'lines' => $this->entryLines()]);

        return null;
    }

    public function view(?string $label = null, ?string $id = null): ?Response
    {
        if (!$label) {
            return $this->refuse('Entry type not specified.', self::HOME);
        }
        $type = $this->typeLabelled($label);
        if ($type === null) {
            return $this->refuse('Entry type not found.', self::HOME);
        }
        $this->title("View {$type['name']} Entry");
        if (empty($id)) {
            return $this->refuse('Entry not specified.', self::HOME);
        }
        $entry = $this->table(EntriesTable::class)->row($id);
        if ($entry === null) {
            return $this->refuse('Entry not found.', self::HOME);
        }

        $lines = $this->entryLines();
        $items = $lines->itemsOf($id);
        $tags = $this->table(TagsTable::class)->byId();
        $this->set(compact('type', 'entry', 'items', 'lines', 'tags'));

        return null;
    }

    /** @param string|list<string> $label @return ?array<string, ?string> */
    private function typeLabelled(string|array $label): ?array
    {
        return $this->table(EntrytypesTable::class)->find()->where(['label IN' => (array)$label])->first();
    }
}
