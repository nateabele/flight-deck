<?php
declare(strict_types=1);

namespace App\Books;

/**
 * A report as a spreadsheet, for download as CSV or in Excel's XML form. Texts are written as
 * they are given: use h() where the report needs it.
 */
final class Sheet
{
    /** @var list<string|list<string>|array{csv: string, cells: list<string>, end?: string}> a string is a line of its own */
    private array $rows = [];

    /** @param string $before what both files start their rows with: some always had an empty line there */
    public function __construct(private readonly string $before = '')
    {
    }

    public function line(string $text = ''): self
    {
        $this->rows[] = $text;

        return $this;
    }

    public function row(string ...$cells): self
    {
        $this->rows[] = array_values($cells);

        return $this;
    }

    /** A row whose CSV form is not written like the others: $csv is that line, $cells the cells for Excel. */
    public function rowWrittenAs(string $csv, string ...$cells): self
    {
        $this->rows[] = ['csv' => $csv, 'cells' => array_values($cells)];

        return $this;
    }

    /** A row whose Excel form does not end its line, as the balance sheet and the profit and loss statement write accounts. */
    public function rowInLine(string ...$cells): self
    {
        $this->rows[] = ['csv' => '"' . implode('","', $cells) . '"', 'cells' => array_values($cells), 'end' => ''];

        return $this;
    }

    /** Moves a name to the right by its level in the tree. */
    public static function indent(int $level): string
    {
        return str_repeat(' ', 6 * max($level, 0));
    }

    // Old behaviour kept: quotes inside a text are not doubled (bugs-found.json: csv-quotes).
    public function csv(): string
    {
        $text = $this->before;
        foreach ($this->rows as $row) {
            $text .= (is_string($row) ? $row : $row['csv'] ?? '"' . implode('","', $row) . '"') . "\n";
        }

        return $text;
    }

    public function xls(): string
    {
        $text = '<?xml version="1.0" encoding="UTF-8"?>' . "\n"
            . '<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:x="urn:schemas-microsoft-com:office:excel" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet" xmlns:html="http://www.w3.org/TR/REC-html40">'
            . "\n<Worksheet ss:Name=\"Report\">\n<Table>\n$this->before";
        foreach ($this->rows as $row) {
            $text .= '<Row>';
            foreach (is_string($row) ? ($row === '' ? [] : [$row]) : $row['cells'] ?? $row as $cell) {
                $text .= '<Cell><Data ss:Type="String">' . $cell . '</Data></Cell>';
            }
            $text .= '</Row>' . (is_string($row) ? "\n" : $row['end'] ?? "\n");
        }

        return $text . "</Table>\n</Worksheet>\n</Workbook>";
    }
}
