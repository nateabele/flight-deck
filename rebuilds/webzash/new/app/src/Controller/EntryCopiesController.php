<?php
declare(strict_types=1);

namespace App\Controller;

use App\Books\EntryCopy;
use App\Mail\Post;
use App\Model\Rules\Checks;
use App\Model\Table\EntriesTable;
use App\Model\Table\EntrytypesTable;
use App\Model\Table\SettingsTable;
use Cake\Http\Response;

/** An entry to give away: printed, mailed or as a file. */
final class EntryCopiesController extends AppController
{
    protected const string HOME = '/entries/index';
    protected const array NEEDS = ['printpreview' => 'view entry', 'email' => 'view entry', 'file' => 'view entry'];
    // The mail window on the pages with entries sends its form by script, without a token.
    protected const array UNCHECKED = ['email'];

    private const string NOT_SPECIFIED = 'Entry not specified.';
    private const string NOT_FOUND = 'Entry not found.';
    private const string BAD_TYPE = 'Invalid entry type.';

    public function printpreview(?string $id = null): ?Response
    {
        $copy = $this->copyOf($id);
        if (is_string($copy)) {
            return $this->refuse($copy, self::HOME);
        }
        $this->set('copy', $copy);
        $this->viewBuilder()->disableAutoLayout();

        return null;
    }

    public function file(?string $id = null): Response
    {
        $copy = $this->copyOf($id);
        if (is_string($copy)) {
            return $this->refuse($copy, self::HOME);
        }
        $this->set('copy', $copy);
        $this->viewBuilder()->disableAutoLayout();

        return $this->render()->withDownload("{$copy->type}_{$copy->number}.html");
    }

    /** Asked for by script; answers {"status": "success" or "error", "msg": what to tell}. */
    public function email(?string $id = null): Response
    {
        $problem = $this->sendCopy($id);
        // Old behaviour kept: other methods than GET, POST and PUT are answered with "null".
        $answer = match ($problem) {
            false => null,
            null => ['status' => 'success', 'msg' => 'Email sent.'],
            default => ['status' => 'error', 'msg' => $problem],
        };

        return $this->getResponse()->withStringBody((string)json_encode($answer));
    }

    /** @return string|false|null what went wrong, null when the mail is out, false when nothing was asked for */
    private function sendCopy(?string $id): string|false|null
    {
        if ($this->getRequest()->is('get')) {
            return 'Method not allowed.';
        }
        $entry = $this->entry($id);
        if (is_string($entry)) {
            return $entry;
        }
        if (!$this->wasSent()) {
            return false;
        }
        if ($this->sent() === []) {
            return 'No data. Please, try again.';
        }
        $to = $this->sent('email');
        if (!Checks::email($to)) {
            return 'Invalid email specified.';
        }
        $copy = $this->copyOf($id);
        if (is_string($copy)) {
            return $copy;
        }

        // The check lets a line end through, the mail server does not.
        return $this->post(rtrim((string)$to, "\n"), $copy) ? null : 'Failed to send email. Please check your email settings.';
    }

    private function post(string $to, EntryCopy $copy): bool
    {
        // Old behaviour kept: the name of the entry type is escaped as if the subject were a page
        // (bugs-found.json: entry-mail-escaped).
        $subject = h($copy->type) . " Number {$copy->number}";
        if ((int)$this->books->settings['email_use_default'] === 1) {
            return $this->mail($to, $subject, 'entry_email', ['copy' => $copy], noteFailure: false);
        }

        return Post::send($this->table(SettingsTable::class)->row(1), $to, $subject, 'entry_email', ['copy' => $copy]);
    }

    /** The entry written out, or the reason why there is none. */
    private function copyOf(?string $id): EntryCopy|string
    {
        $entry = $this->entry($id);
        if (is_string($entry)) {
            return $entry;
        }
        $type = $this->table(EntrytypesTable::class)->row($entry['entrytype_id']);
        if ($type === null) {
            return self::BAD_TYPE;
        }
        $writer = $this->entryLines();

        return EntryCopy::of($this->books, $writer, $entry, $type, $writer->itemsOf($entry['id']));
    }

    /** @return array<string, ?string>|string the row, or the reason why there is none */
    private function entry(?string $id): array|string
    {
        return empty($id) ? self::NOT_SPECIFIED : $this->table(EntriesTable::class)->row($id) ?? self::NOT_FOUND;
    }
}
