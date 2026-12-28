<?php
/* seed.php seed.sql outdir: one SQLite file for each database of the starting data. */
require __DIR__ . '/mysql-to-sqlite.php';
list(, $in, $out) = $argv;
$db = null;
foreach (demo_split_sql(file_get_contents($in)) as $s) {
	if (preg_match('/^CREATE\s+DATABASE\s+`(\w+)`/i', $s, $m)) {
		if ($db) $db->exec('COMMIT');
		@unlink("$out/$m[1].sqlite");
		$db = new PDO("sqlite:$out/$m[1].sqlite");
		$db->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
		$db->exec('PRAGMA user_version=1');
		$db->exec('BEGIN');
		continue;
	}
	if (stripos($s, 'INSERT') === 0) $s = str_replace('\\\\', '\\', $s);
	foreach (demo_mysql_to_sqlite($s) as $t) $db->exec($t);
}
$db->exec('COMMIT');
foreach (glob("$out/*.sqlite") as $f) {
	$d = new PDO("sqlite:$f");
	$n = array();
	foreach ($d->query("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")->fetchAll(PDO::FETCH_COLUMN) as $t) {
		$n[] = $t . ' ' . $d->query("SELECT COUNT(*) FROM \"$t\"")->fetchColumn();
	}
	echo basename($f), ': ', implode(', ', $n), "\n";
}
