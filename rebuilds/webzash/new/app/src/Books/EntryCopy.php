<?php
declare(strict_types=1);

namespace App\Books;

/** One entry written out for somebody else to read: on paper, in a mail or in a file. */
final readonly class EntryCopy
{
    /**
     * @param string $number as people see it, such as RCP-0042/26
     * @param string $sides heading of the column that says 'Dr' or 'Cr'
     * @param list<array{side: string, ledger: string, debit: string, credit: string}> $lines the empty side is ''
     * @param ?string $debitDifference how much more was debited than credited, null when it was not
     * @param ?string $creditDifference the same the other way round
     */
    private function __construct(
        public string $books,
        public string $address,
        public string $currency,
        public string $type,
        public string $number,
        public string $date,
        public string $sides,
        public array $lines,
        public string $debits,
        public string $credits,
        public ?string $debitDifference,
        public ?string $creditDifference,
        public string $narration,
    ) {
    }

    /**
     * @param array<string, ?string> $entry
     * @param array<string, ?string> $type the row of its entry type
     * @param list<array<string, ?string>> $items
     */
    public static function of(OpenBooks $books, EntryLines $writer, array $entry, array $type, array $items): self
    {
        $money = $books->money;
        $over = $money->compare($entry['dr_total'], $entry['cr_total']);

        return new self(
            books: $books->name,
            address: (string)$books->settings['address'],
            currency: $books->currency,
            type: (string)$type['name'],
            number: $books->entryNumber((string)$entry['number'], $entry['entrytype_id']),
            date: $books->dates->fromSql($entry['date']),
            sides: $writer->sides(),
            lines: array_map(fn(array $item): array => [
                'side' => $writer->side((string)$item['dc']),
                'ledger' => $writer->name((string)$item['ledger_id']),
                'debit' => $item['dc'] === 'D' ? $money->show('D', $item['amount']) : '',
                'credit' => $item['dc'] === 'D' ? '' : $money->show('C', $item['amount']),
            ], $items),
            debits: $money->show('D', $entry['dr_total']),
            credits: $money->show('C', $entry['cr_total']),
            debitDifference: $over > 0 ? $money->show('D', $money->subtract($entry['dr_total'], $entry['cr_total'])) : null,
            creditDifference: $over < 0 ? $money->show('C', $money->subtract($entry['cr_total'], $entry['dr_total'])) : null,
            narration: (string)$entry['narration'],
        );
    }
}
