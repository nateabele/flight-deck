<?php
declare(strict_types=1);

namespace App\Test\Books;

use App\Books\Money;
use App\Test\OldAnswers;
use PHPUnit\Framework\TestCase;

final class MoneyTest extends TestCase
{
    public function testAmountsReadAsTheOldProgramWroteThem(): void
    {
        $wrong = [];
        foreach (OldAnswers::of('show') as [$places, $format, $side, $amount, $old]) {
            $new = new Money($places, $format)->show($side, $amount);
            if ($new !== $old) {
                $wrong[OldAnswers::name($places, $format, $side, $amount)] = [$old, $new];
            }
        }
        self::assertSame([], $wrong);
    }

    public function testSumsAreTheOldOnes(): void
    {
        $wrong = [];
        foreach (OldAnswers::of('sums') as [$places, $a, $b, $sum, $difference, $order, $negated]) {
            $money = new Money($places);
            $new = [$money->add($a, $b), $money->subtract($a, $b), $money->compare($a, $b), $money->negate($a)];
            if ($new !== [$sum, $difference, $order, $negated]) {
                $wrong[OldAnswers::name($places, $a, $b)] = [[$sum, $difference, $order, $negated], $new];
            }
        }
        self::assertSame([], $wrong);
    }

    public function testAmountsWithSidesAddUpAsBefore(): void
    {
        $wrong = [];
        foreach (OldAnswers::of('sided') as [$places, $a, $aSide, $b, $bSide, $amount, $side]) {
            $new = new Money($places)->addSided($a, $aSide, $b, $bSide);
            if ($new !== ['amount' => $amount, 'dc' => $side]) {
                $wrong[OldAnswers::name($places, $a, $aSide, $b, $bSide)] = [[$amount, $side], $new];
            }
        }
        self::assertSame([], $wrong);
    }

    public function testDigitsAfterThePointAreCounted(): void
    {
        foreach (OldAnswers::of('places') as [$amount, $places]) {
            self::assertSame($places, Money::typedPlaces($amount), $amount);
        }
    }
}
