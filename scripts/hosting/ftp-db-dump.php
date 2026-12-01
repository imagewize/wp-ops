<?php
/**
 * ftp-db-dump.php — payload for ftp-db-backup.sh. NOT a wp-ops command: this
 * file is uploaded by ftp-db-backup.sh into the remote docroot under a random
 * name, triggered once over HTTPS with a one-time token, and deleted again
 * right after the dump is downloaded.
 *
 * It reads the database credentials from the wp-config.php next to it, dumps
 * the database (mysqldump via shell when the host allows it, PDO otherwise),
 * gzips the result, and writes it next to itself as <self>.sql.gz. It answers
 * only to ?token=<the token injected at upload time> and refuses anything
 * else with 403. Delete it manually if a backup run is interrupted.
 *
 * Security notes: the token is injected by sed at upload time (placeholder
 * __TOKEN__ below); the file name is random; the dump is world-readable on the
 * server only between trigger and cleanup — that window is why the wrapper
 * deletes both files immediately.
 *
 * The logic lives in functions behind a "run only when executed directly"
 * guard so tests/php/ftp-db-dump-test.php can include this file without
 * triggering the web entry point.
 */

/**
 * Parse the DB constants and table prefix out of a wp-config.php without
 * executing it.
 */
function wp_ops_read_wp_config($path) {
    if (!is_readable($path)) {
        return null;
    }
    $src = file_get_contents($path);
    $db = array();
    foreach (array('DB_NAME', 'DB_USER', 'DB_PASSWORD', 'DB_HOST') as $c) {
        // value may contain escaped quotes: capture the delimiter, then any
        // run of escaped chars or non-delimiter chars up to the same delimiter
        if (preg_match("/define\\(\\s*['\"]" . $c . "['\"]\\s*,\\s*(['\"])((?:\\\\.|(?!\\1).)*)\\1\\s*\\)/s", $src, $m)) {
            $raw = $m[2];
            if ($m[1] === "'") {
                // single-quoted PHP strings only escape \\ and \'
                $db[$c] = str_replace(array("\\\\", "\\'"), array("\\", "'"), $raw);
            } else {
                $db[$c] = stripcslashes($raw);
            }
        }
    }
    foreach (array('DB_NAME', 'DB_USER', 'DB_PASSWORD', 'DB_HOST') as $c) {
        if (!isset($db[$c])) {
            return null;
        }
    }
    preg_match("/\$table_prefix\\s*=\\s*['\"]([^'\"]*)['\"]/", $src, $m);
    $db['table_prefix'] = $m[1] ?? 'wp_';
    return $db;
}

/**
 * Build a full SQL dump from a PDO connection. MySQL uses SHOW TABLES / SHOW
 * CREATE TABLE; other drivers (sqlite, used by the test suite) fall back to
 * the sqlite_master catalog. Returns the dump as a string.
 */
function wp_ops_build_dump_sql(PDO $pdo) {
    $driver = $pdo->getAttribute(PDO::ATTR_DRIVER_NAME);
    $sql = "-- wp-ops ftp-db-dump (PDO)\nSET FOREIGN_KEY_CHECKS=0;\n";
    if ($driver === 'sqlite') {
        $tables = $pdo->query(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
        )->fetchAll(PDO::FETCH_COLUMN);
        foreach ($tables as $table) {
            $create = $pdo->query(
                "SELECT sql FROM sqlite_master WHERE type='table' AND name=" . $pdo->quote($table)
            )->fetch(PDO::FETCH_NUM);
            $sql .= "\nDROP TABLE IF EXISTS `$table`;\n" . $create[0] . ";\n";
            $stmt = $pdo->query("SELECT * FROM `$table`");
            while ($r = $stmt->fetch(PDO::FETCH_ASSOC)) {
                $sql .= wp_ops_insert_sql($pdo, $table, $r);
            }
        }
    } else {
        foreach ($pdo->query('SHOW TABLES') as $row) {
            $table = $row[0];
            $create = $pdo->query("SHOW CREATE TABLE `$table`")->fetch(PDO::FETCH_NUM);
            $sql .= "\nDROP TABLE IF EXISTS `$table`;\n" . $create[1] . ";\n";
            $stmt = $pdo->query("SELECT * FROM `$table`");
            while ($r = $stmt->fetch(PDO::FETCH_ASSOC)) {
                $sql .= wp_ops_insert_sql($pdo, $table, $r);
            }
        }
    }
    $sql .= "\nSET FOREIGN_KEY_CHECKS=1;\n";
    return $sql;
}

function wp_ops_insert_sql(PDO $pdo, $table, array $row) {
    $cols = array_map(function ($c) { return "`$c`"; }, array_keys($row));
    $vals = array_map(function ($v) use ($pdo) {
        return $v === null ? 'NULL' : $pdo->quote((string) $v);
    }, array_values($row));
    return 'INSERT INTO `' . $table . '` (' . implode(',', $cols) . ') VALUES (' . implode(',', $vals) . ");\n";
}

// Run only when executed directly (web SAPI with this file as the script),
// never when included from the test suite.
if (isset($_SERVER['SCRIPT_FILENAME']) && realpath($_SERVER['SCRIPT_FILENAME']) === __FILE__) {
    if (!isset($_GET['token']) || !hash_equals('__TOKEN__', $_GET['token'])) {
        http_response_code(403);
        exit('forbidden');
    }

    $db = wp_ops_read_wp_config(__DIR__ . '/wp-config.php');
    if ($db === null) {
        http_response_code(500);
        exit('wp-config.php not readable or missing DB constants');
    }

    $out = __FILE__ . '.sql.gz';

    // Preferred: mysqldump through the shell (needs exec/shell_exec enabled).
    $sql = null;
    if (function_exists('shell_exec')) {
        $bin = trim((string) shell_exec('command -v mysqldump 2>/dev/null'));
        if ($bin !== '') {
            $cmd = sprintf(
                '%s --host=%s --user=%s --password=%s %s 2>/dev/null',
                escapeshellarg($bin),
                escapeshellarg($db['DB_HOST']),
                escapeshellarg($db['DB_USER']),
                escapeshellarg($db['DB_PASSWORD']),
                escapeshellarg($db['DB_NAME'])
            );
            $sql = shell_exec($cmd);
            if ($sql === null || $sql === '' || strpos($sql, 'mysqldump:') !== false) {
                $sql = null;
            }
        }
    }

    // Fallback: PDO dump (works where exec is disabled, which is most shared hosts).
    if ($sql === null) {
        $dsn = 'mysql:host=' . $db['DB_HOST'] . ';dbname=' . $db['DB_NAME'] . ';charset=utf8mb4';
        $pdo = new PDO($dsn, $db['DB_USER'], $db['DB_PASSWORD'], array(
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
        ));
        $sql = wp_ops_build_dump_sql($pdo);
    }

    $gz = gzencode($sql, 9);
    if ($gz === false) {
        http_response_code(500);
        exit('gzencode failed');
    }
    if (file_put_contents($out, $gz) === false) {
        http_response_code(500);
        exit('could not write dump');
    }

    header('Content-Type: text/plain');
    echo 'OK ' . basename($out) . ' ' . strlen($gz) . ' bytes gzipped';
}
