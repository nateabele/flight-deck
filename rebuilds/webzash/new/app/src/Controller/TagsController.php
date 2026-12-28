<?php
declare(strict_types=1);

namespace App\Controller;

use App\Model\Table\EntriesTable;
use App\Model\Table\TagsTable;
use Cake\Http\Exception\MethodNotAllowedException;
use Cake\Http\Response;

/** Tags: coloured labels for entries. */
final class TagsController extends AppController
{
    protected const string HOME = '/tags/index';
    protected const array CLOSED_WHEN_LOCKED = ['add', 'delete'];
    protected const array NEEDS = ['index' => 'view tag', 'add' => 'add tag', 'edit' => 'edit tag', 'delete' => 'delete tag'];

    public function index(): void
    {
        $this->title('Tags');
        $this->actions(['Add Tag' => '/tags/add']);
        $tags = $this->table(TagsTable::class);
        $this->listing($tags->find(), ['Tag.title' => 'asc']);
        $this->set('tags', $tags->byId());
    }

    public function add(): ?Response
    {
        $this->title('Add Tag');
        if (!$this->getRequest()->is('post')) {
            return null;
        }
        $tag = $this->sent('Tag');
        if (empty($tag)) {
            $this->say('No data. Please, try again.', 'danger');

            return null;
        }
        unset($tag['id']);
        $added = $this->together(fn(): bool => $this->table(TagsTable::class)->add($tag) !== null
            && $this->logEvent('Added Tag : ' . $tag['title']) !== null);
        if (!$added) {
            $this->say('Failed to create tag. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Tag \"{$tag['title']}\" created.", self::HOME);
    }

    public function edit(?string $id = null): ?Response
    {
        $this->title('Edit Tag');
        $tags = $this->table(TagsTable::class);
        if (empty($id)) {
            return $this->refuse('Tag not specified.', self::HOME);
        }
        $row = $tags->row($id);
        if ($row === null) {
            return $this->refuse('Tag not found.', self::HOME);
        }
        if (!$this->wasSent()) {
            $this->fill('Tag', $row);

            return null;
        }
        if ($this->books->locked) {
            return $this->refuse(self::LOCKED, self::HOME);
        }
        $tag = (array)$this->sent('Tag');
        unset($tag['id']);
        $changed = $this->together(fn(): bool => $tags->change($id, $tag) && $this->logEvent('Edited Tag : ' . $tag['title']) !== null);
        if (!$changed) {
            $this->fill('Tag', $tag);
            $this->say('Failed to update tag. Please, try again.', 'danger');

            return null;
        }

        return $this->done("Tag \"{$tag['title']}\" updated.", self::HOME);
    }

    public function delete(?string $id = null): Response
    {
        if ($this->getRequest()->is('get')) {
            throw new MethodNotAllowedException();
        }
        $tags = $this->table(TagsTable::class);
        if (empty($id)) {
            return $this->refuse('Tag not specified.', self::HOME);
        }
        $tag = $tags->row($id);
        if ($tag === null) {
            return $this->refuse('Tag not found.', self::HOME);
        }
        if ($this->table(EntriesTable::class)->find()->where(['tag_id' => $id])->count() > 0) {
            return $this->refuse('Tag cannot be deleted since one or more entries are still using it.', self::HOME);
        }
        $this->together(function () use ($tags, $id, $tag): void {
            $tags->remove($id);
            $this->logEvent('Deleted Tag : ' . $tag['title']);
        });

        return $this->done("Tag \"{$tag['title']}\" deleted.", self::HOME);
    }
}
