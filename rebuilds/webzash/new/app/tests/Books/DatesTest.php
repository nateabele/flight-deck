<?php
declare(strict_types=1);

namespace App\Test\Books;

use App\Books\Dates;
use App\Test\OldAnswers;
use PHPUnit\Framework\TestCase;

final class DatesTest extends TestCase
{
    public function testDatesAreReadAndWrittenAsBefore(): void
    {
        foreach (OldAnswers::of('dates') as [$format, $given, $toSql, $fromSql, $withTime]) {
            $dates = new Dates($format);
            $name = OldAnswers::name($format, $given);
            if ($toSql !== null) {
                self::assertSame($toSql, Dates::toSql($given), "to SQL: $name");
                self::assertSame((string)$fromSql, $dates->fromSql($given), "from SQL: $name");
            }
            if ($withTime !== null) {
                self::assertSame((string)$withTime, $dates->fromSqlWithTime($given), "with time: $name");
            }
        }
    }
}
