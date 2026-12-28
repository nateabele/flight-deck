<?php
/**
 * Writes tests/recorded/old-answers.json: what the old program's own functions answer. Runs inside
 * the old program's container (bin/record-old), because it must be the old PHP that answers.
 */
error_reporting(0);
class Configure { static $v = []; static function read($k) { return isset(self::$v[$k]) ? self::$v[$k] : null; } static function write($k, $x) { self::$v[$k] = $x; } }
function __d($domain, $text) { return $text; }
require '/var/www/html/app/Plugin/Webzash/Config/bootstrap.php';

$amounts = array('0', '0.00', '0.004', '-0.004', '0.005', '1', '1.5', '-1', '12', '999', '1000', '-1000', '12345.6', '99999.99', '100000', '-100000.10', '1234567.891', '-1234567.891',
    '10000000', '123456789012.34', '99999999999999.99', '9007199254740993.55', '0.1', '1.005', '2.675', '5.055', '0.285', '1.0049999999', '1234567.885', '8765432109.8765', '99999999999.9949', '-2.6755', '.5', '5.', '+7', '1e3', 'abc', '', ' 5', '5 ', '1,000', null);
$out = array('show' => array(), 'sums' => array(), 'sided' => array(), 'dates' => array(), 'places' => array());
foreach (array(2, 3) as $places) {
    Configure::write('Account.decimal_places', $places);
    foreach (array('none', '##,###.##', '##,##.##', '###,###.##') as $format) {
        Configure::write('Account.currency_format', $format);
        foreach (array('D', 'C', 'X', '') as $side) foreach ($amounts as $a) $out['show'][] = array($places, $format, $side, $a, toCurrency($side, $a));
        // Totals that the old program added as floating numbers.
        foreach (array('D', 'C') as $side) foreach (array(0.0, 0.1 + 0.2, 1500000034667.24, 2450123491457.03, 99999999999999.4, 99999999999999.9, 100000000000000.0, 200000000000000.55) as $a) $out['show'][] = array($places, $format, $side, $a, toCurrency($side, $a));
    }
    foreach ($amounts as $a) foreach ($amounts as $b) {
        $out['sums'][] = array($places, $a, $b, calculate($a, $b, '+'), calculate($a, $b, '-'), calculate($a, $b, '>') ? 1 : (calculate($a, $b, '==') ? 0 : -1), calculate($a, 0, 'n'));
        foreach (array('DD', 'DC', 'CD', 'CC') as $s) { $r = calculate_withdc($a, $s[0], $b, $s[1]); $out['sided'][] = array($places, $a, $s[0], $b, $s[1], $r['amount'], $r['dc']); }
    }
}
$dates = array('2026-04-05', '05-Apr-2026', '5-4-2026', 'Apr-05-2026', '2026-Apr-05', '31-02-2026', '2026-02-30', '', null, 'tomorrow', 'abc', '0000-00-00', '1970-01-01', '05/04/2026', '2026-13-01', '1999-12-31', '2026-04-05 10:20:30', ' 2026-04-05 ');
foreach (array('d-M-Y', 'M-d-Y', 'Y-M-d') as $format) {
    Configure::write('Account.dateformatPHP', $format);
    foreach ($dates as $d) $out['dates'][] = array($format, $d, $d === '' || $d === null || $d === 'tomorrow' ? null : dateToSql($d), $d === '' || $d === null || $d === 'tomorrow' ? null : dateFromSql($d), $d === 'tomorrow' ? null : datetimeFromSqlDateTime($d));
}
foreach (array('1', '1.', '1.2', '1.234', '', 'a.b.c', '-5.10') as $a) $out['places'][] = array($a, countDecimal($a));
echo json_encode($out, JSON_PRESERVE_ZERO_FRACTION);
