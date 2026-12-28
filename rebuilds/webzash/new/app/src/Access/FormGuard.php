<?php
declare(strict_types=1);

namespace App\Access;

use App\Http\Address;
use Cake\Http\ServerRequest;
use Cake\Http\Session;
use Cake\Utility\Hash;
use Cake\Utility\Security;

/**
 * Checks that a sent form is one this program handed to this visitor a moment ago, unchanged:
 * its one-time key is known and not older than half an hour, it goes where it was meant to go,
 * it has exactly the fields it was made with, and its hidden values are untouched.
 *
 * FieldsHelper writes the other half: the hidden _Token[...] fields.
 */
final class FormGuard
{
    private const string STORE = 'formKeys';
    private const int LIFETIME = 30 * 60;
    private const int KEPT = 100;

    public private(set) string $key = '';

    /** @param list<string> $freeFields fields that scripts add or change; they are not checked */
    public function __construct(private readonly Session $session, public private(set) array $freeFields = [])
    {
    }

    /** True when the form is good. A used key is spent. */
    public function accepts(ServerRequest $request): bool
    {
        $data = (array)$request->getData();
        $token = $data['_Token'] ?? null;
        if (!is_array($token) || !is_string($token['fields'] ?? null) || !is_string($token['unlocked'] ?? null) || isset($token['debug'])) {
            return false;
        }
        [$signature, $locked] = explode(':', urldecode($token['fields']), 2) + ['', ''];
        $free = explode('|', urldecode($token['unlocked']));
        unset($data['_Token']);

        [$names, $values] = $this->sentFields($data, explode('|', $locked), $free);
        if (!hash_equals($this->signature(Address::here($request), $names, $values, $free), $signature)) {
            return false;
        }

        $key = $token['key'] ?? '';
        $keys = $this->session->read(self::STORE) ?? [];
        if (!is_string($key) || $key === '' || !isset($keys[$key]) || $keys[$key] < time()) {
            return false;
        }
        unset($keys[$key]);
        $this->session->write(self::STORE, $keys);

        return true;
    }

    /** Makes the key for the forms on the page being built, and forgets the oldest ones. */
    public function renew(): void
    {
        $keys = array_filter($this->session->read(self::STORE) ?? [], fn(int $until): bool => $until >= time());
        $tooMany = count($keys) - self::KEPT;
        if ($tooMany > 0) {
            // As the old program does, one key more than needed is dropped.
            $keys = array_slice($keys, $tooMany + 1, null, true);
        }
        $this->key = bin2hex(random_bytes(32));
        $keys[$this->key] = time() + self::LIFETIME;
        $this->session->write(self::STORE, $keys);
    }

    /**
     * @param list<string> $names every checked field the form has, dotted
     * @param array<string, string> $values the hidden fields, whose values may not change
     * @param list<string> $free
     */
    public function signature(string $action, array $names, array $values, array $free): string
    {
        sort($names, SORT_STRING);
        sort($free, SORT_STRING);
        ksort($values, SORT_STRING);

        return hash_hmac('sha256', json_encode([$action, $names, $values, implode('|', $free)], JSON_THROW_ON_ERROR | JSON_INVALID_UTF8_SUBSTITUTE), Security::getSalt());
    }

    /**
     * @param array<mixed> $data
     * @param list<string> $locked
     * @param list<string> $free
     * @return array{list<string>, array<string, string>}
     */
    private function sentFields(array $data, array $locked, array $free): array
    {
        $flat = Hash::flatten($data);
        $free = array_filter(array_unique([...$this->freeFields, ...$free]), fn(string $name): bool => $name !== '');
        $names = $values = [];
        foreach ($flat as $name => $value) {
            // The items of a multiple choice (ids.0, ids.1) are one field.
            $name = preg_replace('/(\.\d+){1,10}$/', '', (string)$name);
            if (in_array($name, $locked, true)) {
                $values[$name] = (string)($flat[$name] ?? '');
            } elseif (!self::isFree($name, $free)) {
                $names[$name] = $name;
            }
        }

        return [array_values($names), $values];
    }

    /** @param iterable<string> $free */
    public static function isFree(string $name, iterable $free): bool
    {
        foreach ($free as $one) {
            $parts = explode('.', $one);
            if (array_values(array_intersect(explode('.', $name), $parts)) === $parts) {
                return true;
            }
        }

        return false;
    }
}
