<?php
/* pending.php app-dir: the rebuild's addresses whose page is not written yet, as JSON. */
$app = rtrim($argv[1], '/');
$out = [];
foreach (is_file("$app/config/pages.php") ? require "$app/config/pages.php" : [] as $area => $pages) {
	foreach ($pages as $page => [$controller, $action]) {
		$file = "$app/src/Controller/{$controller}Controller.php";
		if (!is_file($file) || !preg_match('/public\s+function\s+' . preg_quote($action, '/') . '\s*\(/', file_get_contents($file))) {
			$out[] = "/$area/$page";
		}
	}
}
echo json_encode($out, JSON_UNESCAPED_SLASHES);
