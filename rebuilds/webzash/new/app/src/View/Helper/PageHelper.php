<?php
declare(strict_types=1);

namespace App\View\Helper;

use App\Books\OpenBooks;
use App\Http\Address;
use App\Listing\Listing;
use Cake\View\Helper;
use Cake\View\Helper\HtmlHelper;

/**
 * Small pieces many pages share: messages, tags, sortable headings, indentation.
 *
 * @property HtmlHelper $Html
 */
final class PageHelper extends Helper
{
    protected array $helpers = ['Html'];

    /** The messages left by say(), once. */
    public function messages(): string
    {
        $session = $this->getView()->getRequest()->getSession();
        $html = '';
        foreach ($session->consume('messages') ?? [] as ['message' => $message, 'kind' => $kind]) {
            $html .= sprintf('<div class="notice %s" role="alert">%s</div>', $kind, h($message));
        }

        return $html;
    }

    /** Said once when a mail could not be sent, unless the page said so itself. */
    public function mailProblem(): string
    {
        return $this->getView()->getRequest()->getSession()->consume('emailError')
            ? $this->notice('Failed to send email. Please check your email settings.')
            : '';
    }

    /** A notice inside the page itself. */
    public function notice(string $text, string $kind = 'danger'): string
    {
        return sprintf('<div class="notice %s" role="alert">%s</div>', $kind, h($text));
    }

    /** A tag's coloured label, linking to its entries. @param array<string, array<string, ?string>> $tags TagsTable::byId() */
    public function tag(?string $id, array $tags): string
    {
        if (empty($id) || $tags === []) {
            return '';
        }
        $tag = $tags[$id] ?? null;
        if ($tag === null) {
            return 'ERROR';
        }

        // Old behaviour kept: the title is escaped twice, so "Q&A" shows as "Q&amp;A" (bugs-found.json: tag-double-escaped).
        return $this->Html->link(h($tag['title']), Address::to('/entries/index', ['tag' => $id]), [
            'class' => 'tag', 'style' => "color:#{$tag['color']};background-color:#{$tag['background']}",
        ]);
    }

    /** A column heading that sorts the list. */
    public function sort(Listing $list, string $column, string $title): string
    {
        return $this->Html->link($title, $list->sortedBy($column), ['class' => ['sort', $list->directionOf($column) ?? '']]);
    }

    /** Moves a name in the account trees to the right, one step for each level. */
    public function indent(int $level): string
    {
        return $level <= 0 ? '' : sprintf('<span class="indent" style="width:%.1frem"></span>', $level * 1.5);
    }

    public function codeAndName(?string $code, ?string $name): string
    {
        return OpenBooks::codeAndName($code, $name);
    }
}
