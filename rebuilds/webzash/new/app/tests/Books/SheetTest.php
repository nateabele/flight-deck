<?php
declare(strict_types=1);

namespace App\Test\Books;

use App\Books\Sheet;
use PHPUnit\Framework\TestCase;

final class SheetTest extends TestCase
{
    public function testARowIsWrittenForBothKindsOfFile(): void
    {
        $sheet = new Sheet()->line('Title')->line()->row(Sheet::indent(1) . 'A', '5.00')->rowWrittenAs('"", "x"', '', 'x');

        self::assertSame("Title\n\n\"      A\",\"5.00\"\n\"\", \"x\"\n", $sheet->csv());
        self::assertStringContainsString(
            '<Row><Cell><Data ss:Type="String">Title</Data></Cell></Row>' . "\n<Row></Row>\n<Row><Cell>",
            $sheet->xls(),
        );
        self::assertStringEndsWith("</Row>\n</Table>\n</Worksheet>\n</Workbook>", $sheet->xls());
    }

    public function testAccountsOfABalanceSheetShareALine(): void
    {
        $sheet = new Sheet("\n")->rowInLine('A', '1')->rowInLine('B', '2')->row('C');

        self::assertSame("\n\"A\",\"1\"\n\"B\",\"2\"\n\"C\"\n", $sheet->csv());
        self::assertStringContainsString("<Table>\n\n<Row>", $sheet->xls());
        self::assertSame(2, substr_count($sheet->xls(), '</Row><Row>'));
    }
}
