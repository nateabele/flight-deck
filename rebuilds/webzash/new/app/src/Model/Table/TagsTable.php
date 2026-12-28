<?php
declare(strict_types=1);

namespace App\Model\Table;

use App\Model\Rules\Rule;

final class TagsTable extends BooksTable
{
    public const string FORM = 'Tag';

    protected function baseName(): string
    {
        return 'tags';
    }

    protected function rules(): array
    {
        return [
            'title' => [
                Rule::must('notBlank', 'Title cannot be empty'),
                Rule::must('isUnique', 'Title is already in use'),
                Rule::must('maxLength', 'Title cannot be more than 100 characters', 100),
            ],
            'color' => [
                Rule::must('notBlank', 'Color cannot be empty'),
                Rule::must('between', 'Color has to be exactly 6 characters', 6, 6),
                Rule::must('hex', 'Color is not a valid hexadecimal color value'),
            ],
            'background' => [
                Rule::must('notBlank', 'Background cannot be empty'),
                Rule::must('between', 'Background has to be exactly 6 characters', 6, 6),
                Rule::must('hex', 'Background is not a valid hexadecimal color value'),
            ],
        ];
    }

    /**
     * Old behaviour kept: titles are escaped here and again by the choice list, so "Q&A" is offered
     * as "Q&amp;A" (bugs-found.json: tag-double-escaped).
     *
     * @return array<string, string> id => title for a choice list, with "(None)" first
     */
    public function choices(): array
    {
        return ['0' => '(None)'] + array_map(h(...), $this->find()->orderBy(['title'])->all()->combine('id', 'title')->toArray());
    }

    /** @return array<string, array<string, ?string>> every tag by id, for View\Helper\TagHelper */
    public function byId(): array
    {
        return $this->find()->all()->indexBy('id')->toArray();
    }
}
