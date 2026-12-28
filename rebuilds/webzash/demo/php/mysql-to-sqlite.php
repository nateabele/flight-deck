<?php
/* MySQL statements in SQLite's dialect. Used at build time on the starting data and at run time
   by both programs, because "create account" sends the old program's own MySQL schema file. */
function demo_mysql_to_sqlite($sql) {
	$s = trim($sql);
	if (preg_match('/^show\s+tables/i', $s)) {
		return array("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'");
	}
	if (preg_match('/^(SET\s+(NAMES|FOREIGN_KEY|SQL_MODE)|GRANT\s|USE\s|DROP\s+DATABASE|CREATE\s+DATABASE)/i', $s)) {
		return array();
	}
	/* SQLite cannot add a foreign key to a table that exists; both programs check for use themselves. */
	if (preg_match('/^ALTER\s+TABLE.*ADD\s+CONSTRAINT/is', $s)) {
		return array();
	}
	if (!preg_match('/^CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?[`"]?(\w+)[`"]?\s*\((.*)\)[^)]*$/is', $s, $m)) {
		return array($sql);
	}
	$cols = array();
	foreach (preg_split('/,\s*(?=[`"\n]|PRIMARY|UNIQUE|KEY|CONSTRAINT|INDEX)/i', $m[2]) as $c) {
		$c = trim($c);
		if ($c === '' || preg_match('/^(KEY|INDEX|CONSTRAINT|PRIMARY\s+KEY|UNIQUE\s+KEY\s+`unique_id`)/i', $c)) {
			continue;
		}
		if (preg_match('/^UNIQUE\s+(?:KEY\s+)?(?:`\w+`\s*)?(\(.*\))/is', $c, $u)) {
			$cols[] = 'UNIQUE ' . $u[1];
			continue;
		}
		if (preg_match('/^([`"]\w+[`"]).*AUTO_INCREMENT/is', $c, $u)) {
			$cols[] = $u[1] . ' INTEGER PRIMARY KEY AUTOINCREMENT';
			continue;
		}
		$c = preg_replace('/\s+(CHARACTER\s+SET|COLLATE)\s+\w+/i', '', $c);
		/* "int" is not a type name CakePHP 2's SQLite driver knows. */
		$c = preg_replace('/^([`"]\w+[`"]\s+)int\b/i', '$1integer', $c);
		/* MySQL compares and sorts text without regard to case. */
		if (preg_match('/^[`"]\w+[`"]\s+(var)?char/i', $c)) {
			$c .= ' COLLATE NOCASE';
		}
		$cols[] = $c;
	}
	return array('CREATE TABLE "' . $m[1] . '" (' . implode(', ', $cols) . ')');
}

/* Statements of a dump: split at a ";" outside quotes. */
function demo_split_sql($text) {
	preg_match_all("/(?:[^;']|'(?:[^'\\\\]|\\\\.|'')*')+/s", $text, $m);
	return array_values(array_filter(array_map('trim', $m[0]), 'strlen'));
}
