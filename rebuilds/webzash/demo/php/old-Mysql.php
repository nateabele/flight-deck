<?php
/* Placed at app/Model/Datasource/Database/Mysql.php, where CakePHP 2 looks before its own
   library: the old program asks for MySQL and gets SQLite that answers as MySQL would. */
App::uses('Sqlite', 'Model/Datasource/Database');
require_once '/www/demo/mysql-to-sqlite.php';

class Mysql extends Sqlite {

	public $description = 'SQLite standing in for MySQL';
	protected $_scale = null;

	public function connect() {
		$name = $this->config['database'];
		$file = '/data/db/' . $name . '.sqlite';
		if (!preg_match('/^\w+$/', $name) || !file_exists($file)) {
			throw new MissingConnectionException(array('class' => get_class($this),
				'message' => "SQLSTATE[HY000] [1049] Unknown database '" . $name . "'"));
		}
		$this->config['database'] = $file;
		$this->config['flags'] = array();
		return parent::connect();
	}

	/* The programs' schema files hold many statements in one query. */
	protected function _execute($sql, $params = array(), $prepareOptions = array()) {
		/* Only a file's text ends in ";": CakePHP's own statements never do. */
		if (!preg_match('/^\s*(CREATE|ALTER|SHOW|SET|DROP)\b|;\s*$/i', $sql)) {
			return parent::_execute($sql, $params, $prepareOptions);
		}
		$result = true;
		foreach (demo_split_sql($sql) as $one) {
			foreach (demo_mysql_to_sqlite($one) as $s) {
				$result = parent::_execute($s, $params, $prepareOptions);
			}
		}
		return $result;
	}

	/* MySQL returns a DECIMAL(25,2), and a SUM of one, as text with its places: 25000.00. */
	public function fetchResult() {
		$row = parent::fetchResult();
		if (!$row) {
			return $row;
		}
		foreach ($this->map as $m) {
			list($table, $column, $type) = $m;
			$v = $row[$table][$column];
			if ($v === null) {
				continue;
			}
			if ($type && preg_match('/decimal\(\d+,\s*(\d+)\)/i', $type, $d)) {
				$row[$table][$column] = number_format((float)$v, $d[1], '.', '');
			} elseif (!$type && stripos($this->_result->queryString, 'SUM(') !== false && is_numeric($v)) {
				$row[$table][$column] = number_format((float)$v, $this->_scale(), '.', '');
			}
		}
		return $row;
	}

	protected function _scale() {
		if ($this->_scale === null) {
			$ddl = $this->_connection->query("SELECT sql FROM sqlite_master WHERE name LIKE '%entryitems'")->fetchColumn();
			$this->_scale = preg_match('/decimal\(\d+,\s*(\d+)\)/i', (string)$ddl, $d) ? (int)$d[1] : 2;
		}
		return $this->_scale;
	}
}
