<?php
declare(strict_types=1);

namespace App\Controller;

use App\Access\FormGuard;
use App\Access\Roles;
use App\Books\BookKeeper;
use App\Books\BooksRefused;
use App\Books\Dates;
use App\Books\EntryLines;
use App\Books\Money;
use App\Books\OpenBooks;
use App\Books\Sheet;
use App\Http\Address;
use App\Listing\Listing;
use App\Mail\Post;
use App\Model\Table\BooksTable;
use App\Model\Table\LogsTable;
use App\Model\Table\SiteSettingsTable;
use App\View\AppView;
use Cake\Controller\Controller;
use Cake\Core\Configure;
use Cake\Datasource\ConnectionManager;
use Cake\Event\EventInterface;
use Cake\Http\Exception\ForbiddenException;
use Cake\Http\Exception\InternalErrorException;
use Cake\Http\Exception\NotFoundException;
use Cake\Http\Response;
use Cake\Http\Session;
use Cake\ORM\Query\SelectQuery;
use Cake\ORM\TableRegistry;
use Closure;
use Throwable;

/**
 * What happens before every page, in this order: open the books the person chose, refuse changes
 * to locked books, check the sent form, check who is signed in, check what they may do. A page
 * says what it needs with the constants below.
 */
abstract class AppController extends Controller
{
    protected const string SIGNED_IN = 'signed in';
    protected const string ADMINISTRATOR = 'administrator';

    protected const string LOCKED = 'Sorry, no changes are possible since the account is locked.';

    /** Whether the pages work on the open books, or on the program itself. */
    protected const bool USES_BOOKS = true;

    /** 'default', 'admin' (administration), 'user' (nobody signed in yet), 'print' or 'setup'. */
    protected const string LAYOUT = 'default';

    /** Pages anybody may open. @var list<string> */
    protected const array OPEN = [];

    /** page => SIGNED_IN, ADMINISTRATOR or something a role may do (see App\Access\Roles). @var array<string, string> */
    protected const array NEEDS = [];

    /** Pages that turn back at once when the books are locked. @var list<string> */
    protected const array CLOSED_WHEN_LOCKED = [];

    /** Where people are sent when the books are locked. */
    protected const string HOME = '/dashboard/index';

    /** Form fields that scripts add or change. @var list<string> */
    protected const array FREE_FIELDS = [];

    /** Pages whose sent forms are not checked. @var list<string> */
    protected const array UNCHECKED = [];

    protected ?OpenBooks $books = null;
    protected FormGuard $guard;
    private string $pageTitle = '';

    /** @var array<string, string> */
    private array $pageActions = [];

    public function initialize(): void
    {
        $this->viewBuilder()->setClassName(AppView::class)->setLayout(static::LAYOUT);
        $this->guard = new FormGuard($this->session(), static::FREE_FIELDS);
    }

    public function beforeFilter(EventInterface $event): void
    {
        $answer = $this->turnBack();
        if ($answer !== null) {
            $event->setResult($answer);
            $event->stopPropagation();
        }
    }

    private function turnBack(): ?Response
    {
        return $this->openMaster()
            ?? $this->openBooks()
            ?? $this->beforePage()
            ?? ($this->pageName() === 'nothingHere' ? null : $this->checkForm() ?? $this->checkPerson());
    }

    /** For an area's own checks, before the form and the person are looked at. */
    protected function beforePage(): ?Response
    {
        // Old behaviour kept: a page asked for in capitals is open in locked books as well
        // (bugs-found.json: letter-case-of-addresses).
        if ($this->books?->locked && !$this->getRequest()->getParam('capital') && in_array($this->pageName(), static::CLOSED_WHEN_LOCKED, true)) {
            return $this->refuse(self::LOCKED, static::HOME);
        }

        return null;
    }

    protected function openMaster(): ?Response
    {
        try {
            if (!Configure::read('Webzash.masterReady')) {
                (new BookKeeper($this->session()))->close();

                return $this->go('/wzsetups/index');
            }
            ConnectionManager::get('master')->getDriver()->connect();
        } catch (Throwable) {
            (new BookKeeper($this->session()))->close();

            return $this->refuse('Error connection to main database. Please check your database settings.', '/wzsetups/index');
        }

        return null;
    }

    protected function openBooks(): ?Response
    {
        // Old behaviour kept: with a capital first letter (/Admin/index) administration pages want
        // open books too (bugs-found.json: letter-case-of-addresses).
        if (!(static::USES_BOOKS || $this->getRequest()->getParam('capitalArea')) || !$this->person('id')) {
            return null;
        }
        try {
            $this->books = BooksTable::$books = (new BookKeeper($this->session()))->open();
        } catch (BooksRefused $refused) {
            return $this->refuse($refused->getMessage(), $refused->goTo);
        }

        return null;
    }

    private function checkForm(): ?Response
    {
        $sent = $this->sent();
        // A form that came without any field is not one of ours either.
        $changes = $sent !== [] || $this->getRequest()->is(['post', 'put', 'patch', 'delete']);
        if ($changes && !in_array($this->pageName(), static::UNCHECKED, true) && !$this->guard->accepts($this->getRequest())) {
            return $this->refuse('CSRF Token Expired ! You have exceeded the time limit set to complete a request, so for security reasons you need to redo whatever you were trying to do.', '/dashboard/index');
        }
        $this->guard->renew();
        unset($sent['_Token']);
        $this->setRequest($this->getRequest()->withParsedBody($sent));

        return null;
    }

    private function checkPerson(): ?Response
    {
        $page = $this->pageName();
        if ($this->person()) {
            $this->session()->delete('goTo');
        }
        if (in_array($page, static::OPEN, true)) {
            return null;
        }
        if (!$this->person()) {
            if ($this->getRequest()->is('ajax')) {
                throw new ForbiddenException();
            }
            $this->session()->write('goTo', Address::here($this->getRequest()));

            return $this->go('/wzusers/login');
        }
        // Old behaviour kept: a page asked for in capitals (/accounts/Show) is for administrators
        // only, and turns others away without a word (bugs-found.json: letter-case-of-addresses).
        $need = $this->getRequest()->getParam('capital') ? null : static::NEEDS[$page] ?? null;
        $may = match ($need) {
            self::SIGNED_IN => true,
            self::ADMINISTRATOR, null => $this->person('role') === 'admin',
            default => $this->may($need),
        };
        if ($may) {
            return null;
        }
        if ($need !== null) {
            $this->say('Access denied.', 'danger');
        }

        return $this->go(Address::before($this->getRequest(), '/dashboard/index'));
    }

    /** What the person's role in the open books allows. */
    protected function may(string $deed): bool
    {
        return Roles::may($this->session()->read('books.role'), $deed);
    }

    public function beforeRender(EventInterface $event): void
    {
        if ($this->getRequest()->getParam('capital') && preg_match('/.[A-Z]/', $this->getRequest()->getParam('page'))) {
            // Old behaviour kept: /tags/Index is shown, /tags/INDEX is not (bugs-found.json: letter-case-of-addresses).
            throw new InternalErrorException();
        }
        $this->set([
            'books' => $this->books,
            'money' => $this->books?->money ?? new Money(),
            'dates' => $this->books?->dates ?? new Dates(''),
            'guard' => $this->guard,
            'title' => $this->pageTitle,
            'actions' => $this->pageActions,
        ]);
    }

    /** An address in this area that names no page. */
    public function nothingHere(): never
    {
        throw new NotFoundException();
    }

    protected function title(string $title): void
    {
        $this->pageTitle = $title;
    }

    /** The buttons above the page: ['Add Group' => '/groups/add']. @param array<string, string> $links */
    protected function actions(array $links): void
    {
        $this->pageActions = $links;
    }

    /** Leaves a message for the next page that is shown. $kind is 'success' or 'danger'. */
    protected function say(string $message, string $kind): void
    {
        $messages = $this->session()->read('messages') ?? [];
        $messages[] = compact('message', 'kind');
        $this->session()->write('messages', $messages);
    }

    /** Sends the person to another page of the program. */
    protected function go(string $address): Response
    {
        return $this->redirect($address);
    }

    /** say() a problem and go(). */
    protected function refuse(string $message, string $goTo): Response
    {
        $this->say($message, 'danger');

        return $this->go($goTo);
    }

    /** say() good news and go(). */
    protected function done(string $message, string $goTo): Response
    {
        $this->say($message, 'success');

        return $this->go($goTo);
    }

    /** The sent form, or one of its fields: sent('Tag.title'). */
    protected function sent(?string $field = null, mixed $default = null): mixed
    {
        return $field === null ? (array)$this->getRequest()->getData() : $this->getRequest()->getData($field, $default);
    }

    /** Puts values in the form that is shown: fill('Tag', $row). @param array<string, mixed> $values */
    protected function fill(string $form, array $values): void
    {
        $this->setRequest($this->getRequest()->withData($form, $values));
    }

    /** Whether a form was sent (POST, or PUT when it changes something that exists). */
    protected function wasSent(): bool
    {
        return $this->getRequest()->is(['post', 'put']);
    }

    /** A name:value part of the address, such as page:2. */
    protected function named(string $name, ?string $default = null): mixed
    {
        return $this->getRequest()->getParam('named')[$name] ?? $default;
    }

    /**
     * The signed-in person's row of the users table (without the password), or one column of it.
     * Old behaviour kept: it is the row as it was at sign-in; whoever is disabled or removed since
     * works on until signing out (bugs-found.json: changes-wait-for-next-sign-in).
     */
    protected function person(?string $column = null): mixed
    {
        return $this->session()->read($column === null ? 'person' : "person.$column");
    }

    protected function session(): Session
    {
        return $this->getRequest()->getSession();
    }

    /**
     * @template T of \Cake\ORM\Table
     * @param class-string<T> $class
     * @return T
     */
    protected function table(string $class): \Cake\ORM\Table
    {
        return TableRegistry::getTableLocator()->get($class);
    }

    /** Notes in the books' log what was done. $level: 1 done, 2 notice, 3 failure. */
    protected function logEvent(string $message, int $level = 1): bool
    {
        return $this->table(LogsTable::class)->note($message, $level, $this->getRequest());
    }

    /**
     * Sends a mail with the site's mail settings. $noteFailure shows a message on the next page
     * when it could not be sent.
     *
     * @param array<string, mixed> $vars
     */
    protected function mail(string $to, string $subject, string $template, array $vars, bool $noteFailure = true): bool
    {
        $site = $this->table(SiteSettingsTable::class)->row(1);
        $sent = $site !== null && Post::send($site, $to, $subject, $template, $vars + [
            'sitename' => $site['sitename'],
            'loginAddress' => $this->site('/wzusers/login'),
        ]);
        if (!$sent && $noteFailure) {
            $this->session()->write('emailError', true);
        }

        return $sent;
    }

    /** A page's full address, for use outside the program. */
    protected function site(string $page): string
    {
        return $this->getRequest()->scheme() . '://' . $this->getRequest()->host() . $page;
    }

    /** Forgets who was signed in; the books stay chosen until somebody else signs in. */
    protected function signOut(): void
    {
        $this->session()->delete('person');
        $this->session()->delete('goTo');
        $this->session()->renew();
    }

    /** Writes the ledgers of entries, "Dr/Cr" or "By/To" as the site says. Pages with entries set it as 'lines'. */
    protected function entryLines(): EntryLines
    {
        return new EntryLines($this->session()->read('site.drcr_toby') === 'toby');
    }

    /** 'csv', 'xls' or 'print' when the address asks for the report in that form (/downloadcsv:true). */
    protected function reportForm(): ?string
    {
        $named = $this->getRequest()->getParam('named');

        return match (true) {
            isset($named['downloadcsv']) => 'csv',
            isset($named['downloadxls']) => 'xls',
            isset($named['print']) => 'print',
            default => null,
        };
    }

    /** Hands out a report as a file: trialbalance.csv or trialbalance.xls. */
    protected function download(Sheet $sheet, string $name, string $form): Response
    {
        $type = $form === 'csv' ? 'text/csv' : 'application/vnd.ms-excel';

        return $this->getResponse()->withType($type)->withStringBody($form === 'csv' ? $sheet->csv() : $sheet->xls())
            ->withDownload("$name.$form");
    }

    /**
     * Runs a change to the books as one piece: either all of it is kept or, when $work returns
     * false, nothing.
     */
    protected function together(Closure $work, string $connection = 'books'): bool
    {
        return (bool)ConnectionManager::get($connection)->transactional(fn() => $work() !== false);
    }

    /**
     * One page of a long list; the view gets it as $list.
     *
     * @param array<string, string> $order the usual order, such as ['Tag.title' => 'asc']
     * @param ?int $perPage the number of rows on a page when it is not the one from the site settings
     */
    protected function listing(SelectQuery $query, array $order, ?int $perPage = null): Listing
    {
        $listing = Listing::of($query, $order, $this->getRequest(), $perPage ?? (int)($this->session()->read('site.row_count') ?? 10));
        $this->set('list', $listing);

        return $listing;
    }

    protected function pageName(): string
    {
        return (string)$this->getRequest()->getParam('action');
    }
}
