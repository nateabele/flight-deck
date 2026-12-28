<?php
declare(strict_types=1);

namespace App\View\Helper;

use App\Access\FormGuard;
use App\Http\Address;
use App\Model\Table\RecordTable;
use Cake\ORM\TableRegistry;
use Cake\Utility\Hash;
use Cake\Utility\Inflector;
use Cake\View\Helper;

/**
 * Forms. A field takes its kind and greatest length from the database column it fills, its value
 * from what was sent or filled in, and its problem from the table's last refusal:
 *
 *     echo $this->Fields->open(TagsTable::class);
 *     echo $this->Fields->input('title', ['label' => 'Title']);
 *     echo $this->Fields->buttons('Submit', ['Cancel' => '/tags/index']);
 *     echo $this->Fields->close();
 *
 * close() adds the hidden fields FormGuard checks.
 */
final class FieldsHelper extends Helper
{
    private string $form = '';
    private ?RecordTable $table = null;
    private string $action = '';

    /** @var array<string, string> checked fields of the open form, dotted */
    private array $names = [];

    /** @var array<string, string> its hidden fields, with their values */
    private array $values = [];

    private int $postButtons = 0;

    /**
     * @param ?string $of the table a row is edited of, a form name such as 'Search', or null for unnamed fields
     * @param array{files?: bool, action?: string, method?: string, class?: string, columns?: class-string<RecordTable>} $options
     */
    public function open(?string $of, array $options = []): string
    {
        $isTable = $of !== null && is_subclass_of($of, RecordTable::class);
        $this->table = $isTable ? TableRegistry::getTableLocator()->get($of) : null;
        $this->form = $isTable ? $of::FORM : (string)$of;
        $this->names = $this->values = [];
        $request = $this->getView()->getRequest();
        $this->action = $options['action'] ?? Address::here($request);
        // A form filled from a row that exists changes that row.
        $changes = $this->form !== '' && !empty($request->getData($this->form . '.id'));

        return sprintf(
            '<form action="%s" method="post" class="%s"%s accept-charset="utf-8">%s',
            h($this->action),
            h($options['class'] ?? 'fields'),
            empty($options['files']) ? '' : ' enctype="multipart/form-data"',
            ($options['method'] ?? ($changes ? 'put' : 'post')) === 'put' ? '<input type="hidden" name="_method" value="PUT">' : '',
        );
    }

    /**
     * One field with its label and problem.
     *
     * @param array{label?: string|false, type?: string, options?: array<int|string, string>, default?: mixed, value?: mixed,
     *   multiple?: bool, disabled?: bool|array<int|string>, maxlength?: int, rows?: int, before?: string, after?: string, hint?: string,
     *   class?: string, id?: string, legend?: string, attributes?: array<string, mixed>, error?: bool} $options before and after are HTML
     */
    public function input(string $name, array $options = []): string
    {
        $path = $this->path($name);
        $field = substr($path, (int)strrpos('.' . $path, '.'));
        $type = $options['type'] ?? $this->kindOf($field, $options);
        $id = $options['id'] ?? $this->id($path);
        $label = $options['label'] ?? Inflector::humanize(preg_replace('/_id$/', '', $field));
        $value = $options['value'] ?? $this->value($path) ?? $options['default'] ?? null;
        if (is_array($value) && !in_array($type, ['select', 'checkboxes', 'hidden'], true)) {
            // Somebody sent a list for a single field.
            $value = match ($type) {
                'checkbox' => null,
                'radio' => 'Array', // a value, but none of the choices
                'textarea' => $this->listAsText($value),
                default => self::joined($value),
            };
        }
        $problem = ($options['error'] ?? true) ? $this->problem($path) : null;

        $attributes = ['id' => $id] + ($options['attributes'] ?? []);
        if (isset($options['class'])) {
            $attributes['class'] = $options['class'];
        }
        if (($options['disabled'] ?? false) === true) {
            $attributes['disabled'] = true;
        } else {
            $this->names[$path] = $path;
        }
        if ($problem !== null) {
            $attributes['aria-invalid'] = 'true';
            $attributes['aria-describedby'] = "$id-problem";
        }

        $control = match ($type) {
            'hidden' => $this->hidden($name, $value),
            'select' => $this->select($path, $value, $options, $attributes),
            'radio' => $this->radio($path, $value, $options, $attributes),
            'checkboxes' => $this->checkboxes($path, $value, $options, $id),
            'checkbox' => $this->checkbox($path, $value, $options, $attributes),
            'textarea' => $this->textarea($path, $value, $options, $attributes + $this->length($field, $type, $options)),
            'file' => $this->tag('input', ['type' => 'file', 'name' => $this->fullName($path)] + $attributes),
            default => $this->tag('input', ['type' => $type, 'name' => $this->fullName($path)] + $attributes
                + $this->length($field, $type, $options)
                + ['value' => $value === null ? null : (string)$value]
                + ($type === 'number' ? ['step' => $this->step($field)] : [])),
        };
        if ($type === 'hidden') {
            return $control;
        }

        $labelHtml = $label === false || $type === 'radio' ? '' : sprintf('<label for="%s">%s</label>', h($id), h($label));
        $behind = ($options['after'] ?? '')
            . (isset($options['hint']) ? '<span class="hint">' . h($options['hint']) . '</span>' : '')
            . ($problem === null ? '' : sprintf('<span class="problem" id="%s-problem">%s</span>', h($id), h($problem)));
        $control = ($options['before'] ?? '') . $control;
        $wrong = $problem === null ? '' : ' wrong';
        if ($type === 'checkboxes') {
            return sprintf('<fieldset class="field checkboxes%s"><legend>%s</legend>%s</fieldset>', $wrong, h($label), $control . $behind);
        }

        return sprintf(
            '<div class="field %s%s">%s</div>',
            h($type),
            $wrong,
            $type === 'checkbox' ? $control . $labelHtml . $behind : $labelHtml . $control . $behind,
        );
    }

    /** A hidden field; the value sent back must be the same. */
    public function hidden(string $name, mixed $value = null): string
    {
        $path = $this->path($name);
        $value ??= $this->value($path);
        unset($this->names[$path]);
        $this->values[$path] = (string)$value;

        return $this->tag('input', ['type' => 'hidden', 'name' => $this->fullName($path), 'value' => (string)$value]);
    }

    /** The button that sends the form, followed by links. @param array<string, string> $links text => address */
    public function buttons(string $send, array $links = []): string
    {
        $html = $this->submit($send);
        foreach ($links as $text => $address) {
            $html .= sprintf('<a class="button quiet" href="%s">%s</a>', h($address), h($text));
        }

        return '<div class="buttons">' . $html . '</div>';
    }

    public function submit(string $text): string
    {
        return $this->tag('input', ['type' => 'submit', 'class' => 'button', 'value' => $text]);
    }

    public function close(): string
    {
        return $this->guardFields($this->action, array_values($this->names), $this->values) . '</form>';
    }

    /** A button that asks and then sends a form of its own, for deleting. */
    public function postButton(string $text, string $address, ?string $question = null, string $class = 'link danger'): string
    {
        $id = 'post-' . ++$this->postButtons;
        $form = sprintf(
            '<form action="%s" method="post" id="%s" hidden>%s</form>',
            h($address), $id, $this->guardFields($address, [], []),
        );

        return $form . $this->tag('button', ['type' => 'submit', 'form' => $id, 'class' => $class, 'data-confirm' => $question], h($text));
    }

    /** What is wrong with a field, after a refusal. */
    public function problem(string $path): ?string
    {
        $parts = explode('.', $path);
        $errors = $this->getView()->get('errors') ?? $this->table?->errors ?? [];

        return $errors[$path] ?? (count($parts) <= 2 && ($this->form === '' || $parts[0] === $this->form) ? $errors[end($parts)] ?? null : null);
    }

    /**
     * @param list<string> $names
     * @param array<string, string> $values
     */
    private function guardFields(string $action, array $names, array $values): string
    {
        $guard = $this->getView()->get('guard');
        assert($guard instanceof FormGuard);
        $names = array_values(array_filter($names, fn(string $name): bool => !isset($values[$name]) && !FormGuard::isFree($name, $guard->freeFields)));
        $values = array_filter($values, fn(string $name): bool => !FormGuard::isFree($name, $guard->freeFields), ARRAY_FILTER_USE_KEY);
        ksort($values, SORT_STRING);
        $html = '';
        foreach ([
            'key' => $guard->key,
            'fields' => urlencode($guard->signature($action, $names, $values, $guard->freeFields) . ':' . implode('|', array_keys($values))),
            'unlocked' => urlencode(implode('|', $guard->freeFields)),
        ] as $name => $value) {
            $html .= $this->tag('input', ['type' => 'hidden', 'name' => "_Token[$name]", 'value' => $value, 'autocomplete' => 'off']);
        }

        return $html;
    }

    private function path(string $name): string
    {
        return $this->form === '' || str_contains($name, '.') ? $name : "$this->form.$name";
    }

    private function fullName(string $path): string
    {
        return 'data[' . str_replace('.', '][', $path) . ']';
    }

    private function id(string $path): string
    {
        return implode('', array_map(ucfirst(...), preg_split('/[._]/', $path)));
    }

    private function value(string $path): mixed
    {
        return Hash::get((array)$this->getView()->getRequest()->getData(), $path);
    }

    /** @param array<string, mixed> $options */
    private function kindOf(string $field, array $options): string
    {
        $column = $this->column($field);

        return match (true) {
            isset($options['options']) => 'select',
            in_array($field, ['password', 'passwd', 'psword'], true) => 'password',
            $field === 'email' => 'email',
            $column !== null && $field === 'id' => 'hidden',
            str_ends_with($field, '_id') => 'select',
            $column === null => 'text',
            default => match ($column['type']) {
                'text' => 'textarea',
                'integer', 'biginteger', 'smallinteger', 'tinyinteger', 'decimal', 'float' => 'number',
                'date', 'datetime' => $column['type'],
                'boolean' => 'checkbox',
                default => 'text',
            },
        };
    }

    /** @return ?array{type: string, length: ?int, null: bool, default: ?string} */
    private function column(string $field): ?array
    {
        return $this->table?->columns()[$field] ?? null;
    }

    /** @param array<string, mixed> $options */
    private function length(string $field, string $type, array $options): array
    {
        if (isset($options['maxlength'])) {
            return ['maxlength' => $options['maxlength']];
        }
        $column = $this->column($field);
        if (!in_array($type, ['text', 'textarea', 'email', 'tel', 'url', 'search'], true) || $column === null || $column['length'] === null
            || in_array($column['type'], ['decimal', 'time', 'datetime'], true)) {
            return [];
        }

        return ['maxlength' => $column['length']];
    }

    private function step(string $field): ?string
    {
        return ($this->column($field)['type'] ?? '') === 'decimal' ? 'any' : null;
    }

    /** @param array<string, mixed> $options @param array<string, mixed> $attributes */
    private function select(string $path, mixed $value, array $options, array $attributes): string
    {
        $multiple = !empty($options['multiple']);
        // Numbers are compared as numbers: ' 18' and '18.0' choose 18.
        $isChosen = fn(string $key): bool => array_any(
            array_map(strval(...), (array)$value),
            fn(string $one): bool => $one === $key
                || (is_numeric($key) && is_numeric($one) && $one === rtrim($one) && $one == $key),
        );
        $closed = is_array($options['disabled'] ?? null) ? array_map(strval(...), $options['disabled']) : [];
        $html = '';
        foreach ($options['options'] ?? [] as $key => $text) {
            $html .= $this->tag('option', [
                'value' => (string)$key,
                'selected' => $isChosen((string)$key),
                'disabled' => in_array((string)$key, $closed, true),
            ], h($text));
        }
        // So that choosing nothing is also sent.
        $before = $multiple ? $this->tag('input', ['type' => 'hidden', 'name' => $this->fullName($path), 'value' => '']) : '';

        return $before . $this->tag('select', ['name' => $this->fullName($path) . ($multiple ? '[]' : ''), 'multiple' => $multiple] + $attributes, $html);
    }

    /** @param array<string, mixed> $options @param array<string, mixed> $attributes */
    private function checkbox(string $path, mixed $value, array $options, array $attributes): string
    {
        $name = $this->fullName($path);

        return $this->tag('input', ['type' => 'hidden', 'name' => $name, 'value' => '0', 'disabled' => $attributes['disabled'] ?? false])
            . $this->tag('input', ['type' => 'checkbox', 'name' => $name, 'value' => '1', 'checked' => $options['checked'] ?? (is_numeric($value) && (float)$value === 1.0)] + $attributes);
    }

    /** A box for each choice; any number of them can be ticked. @param array<string, mixed> $options */
    private function checkboxes(string $path, mixed $value, array $options, string $id): string
    {
        $chosen = array_map(strval(...), (array)$value);
        // So that ticking nothing is also sent.
        $html = $this->tag('input', ['type' => 'hidden', 'name' => $this->fullName($path), 'value' => '']);
        foreach ($options['options'] as $key => $text) {
            $html .= '<label class="choice">' . $this->tag('input', [
                'type' => 'checkbox', 'name' => $this->fullName($path) . '[]', 'value' => (string)$key,
                'checked' => in_array((string)$key, $chosen, true), 'id' => $id . $key,
            ]) . ' ' . h($text) . '</label>';
        }

        return $html;
    }

    /** @param array<string, mixed> $options @param array<string, mixed> $attributes */
    private function radio(string $path, mixed $value, array $options, array $attributes): string
    {
        $name = $this->fullName($path);
        $html = (string)$value === '' ? $this->tag('input', ['type' => 'hidden', 'name' => $name, 'value' => '']) : '';
        foreach ($options['options'] as $key => $text) {
            $id = $attributes['id'] . ucfirst(preg_replace('/\W/', '', (string)$key));
            $html .= '<label class="choice">' . $this->tag('input', ['type' => 'radio', 'name' => $name, 'value' => (string)$key, 'checked' => $value !== null && (string)$key === (string)$value, 'id' => $id] + $attributes) . ' ' . h($text) . '</label>';
        }
        $legend = $options['legend'] ?? null;

        return $legend === null ? $html : '<fieldset><legend>' . h($legend) . '</legend>' . $html . '</fieldset>';
    }

    /** @param array<mixed> $values */
    private static function joined(array $values): string
    {
        return implode(' ', array_map(fn(mixed $value): string => is_array($value) ? 'Array' : (string)$value, $values));
    }

    /**
     * Old behaviour kept: a list sent for a large text comes back written like the attributes of a tag
     * (bugs-found.json: list-in-large-text).
     *
     * @param array<mixed> $values
     */
    private function listAsText(array $values): string
    {
        $text = '';
        foreach ($values as $name => $value) {
            $value = is_array($value) ? self::joined($value) : (string)$value;
            $text .= is_int($name) ? " $value=\"$value\"" : sprintf(' %s="%s"', $name, h($value));
        }

        return $text;
    }

    /** @param array<string, mixed> $options @param array<string, mixed> $attributes */
    private function textarea(string $path, mixed $value, array $options, array $attributes): string
    {
        return $this->tag('textarea', ['name' => $this->fullName($path), 'rows' => $options['rows'] ?? 6] + $attributes, h((string)$value));
    }

    /** @param array<string, mixed> $attributes true writes the name alone; false and null leave it out */
    private function tag(string $tag, array $attributes, ?string $content = null): string
    {
        $html = "<$tag";
        foreach ($attributes as $name => $value) {
            if ($value === true) {
                $html .= " $name";
            } elseif ($value !== false && $value !== null) {
                $html .= " $name=\"" . h((string)$value) . '"';
            }
        }

        return $html . '>' . ($content === null ? '' : "$content</$tag>");
    }
}
