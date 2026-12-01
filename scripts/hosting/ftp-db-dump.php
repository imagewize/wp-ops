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
 * else with 403, and deletes itself after the first authorised request.
 * Delete it manually if a backup run is interrupted before that.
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
 * Stream a full SQL dump of a PDO connection through $write(string). Nothing
 * is accumulated: each statement is handed to the writer as it is built, so
 * memory stays flat whatever the database size (shared hosts cap PHP near
 * 128M). MySQL uses SHOW TABLES / SHOW CREATE TABLE; other drivers (sqlite,
 * used by the test suite) fall back to the sqlite_master catalog.
 *
 * Under an unbuffered MySQL connection only one result set may be open at a
 * time, so every metadata query is fully fetched before the row SELECT runs.
 */
function wp_ops_dump_pdo(PDO $pdo, $write) {
    $driver = $pdo->getAttribute(PDO::ATTR_DRIVER_NAME);
    $write("-- wp-ops ftp-db-dump (PDO)\n");
    if ($driver !== 'sqlite') {
        $write("SET NAMES utf8mb4;\n");
    }
    $write("SET FOREIGN_KEY_CHECKS=0;\n");
    if ($driver === 'sqlite') {
        $tables = $pdo->query(
            "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'"
        )->fetchAll(PDO::FETCH_COLUMN);
    } else {
        $tables = $pdo->query('SHOW TABLES')->fetchAll(PDO::FETCH_COLUMN);
    }
    foreach ($tables as $table) {
        if ($driver === 'sqlite') {
            $create = $pdo->query(
                "SELECT sql FROM sqlite_master WHERE type='table' AND name=" . $pdo->quote($table)
            )->fetch(PDO::FETCH_NUM);
            $ddl = $create[0];
        } else {
            $create = $pdo->query("SHOW CREATE TABLE `$table`")->fetch(PDO::FETCH_NUM);
            $ddl = $create[1];
        }
        $write("\nDROP TABLE IF EXISTS `$table`;\n" . $ddl . ";\n");
        $stmt = $pdo->query("SELECT * FROM `$table`");
        while ($r = $stmt->fetch(PDO::FETCH_ASSOC)) {
            $write(wp_ops_insert_sql($pdo, $table, $r));
        }
        $stmt->closeCursor();
    }
    $write("\nSET FOREIGN_KEY_CHECKS=1;\n");
}

/**
 * Whole-dump-as-a-string convenience over wp_ops_dump_pdo(), for tests and
 * small databases. The web entry point streams instead.
 */
function wp_ops_build_dump_sql(PDO $pdo) {
    $sql = '';
    wp_ops_dump_pdo($pdo, function ($chunk) use (&$sql) { $sql .= $chunk; });
    return $sql;
}

function wp_ops_insert_sql(PDO $pdo, $table, array $row) {
    $cols = array_map(function ($c) { return "`$c`"; }, array_keys($row));
    $vals = array_map(function ($v) use ($pdo) {
        return $v === null ? 'NULL' : $pdo->quote((string) $v);
    }, array_values($row));
    return 'INSERT INTO `' . $table . '` (' . implode(',', $cols) . ') VALUES (' . implode(',', $vals) . ");\n";
}

/**
 * Run mysqldump into $sqlPath and report whether the dump is complete.
 *
 * Complete means: exit status 0 AND the file ends with mysqldump's
 * "-- Dump completed" trailer. Stderr is discarded, so a mysqldump that dies
 * halfway (lock timeout, killed, lost connection) leaves non-empty output that
 * would otherwise pass for a backup. The credentials go through a 0600
 * --defaults-extra-file, not the command line, so they stay out of `ps`.
 * $bin is a parameter so tests can substitute a fake.
 */
function wp_ops_dump_mysqldump(array $db, $bin, $sqlPath) {
    $host = $db['DB_HOST'];
    $port = null;
    $socket = null;
    if (preg_match('/^(.*):(\d+)$/', $host, $m)) {
        $host = $m[1];
        $port = $m[2];
    } elseif (preg_match('/^(.*):(\/.*)$/', $host, $m)) {
        $host = $m[1];
        $socket = $m[2];
    }
    $q = function ($v) { return '"' . addcslashes($v, "\\\"") . '"'; };
    $cnf = tempnam(sys_get_temp_dir(), 'wpopscnf');
    if ($cnf === false) {
        return false;
    }
    chmod($cnf, 0600);
    $ini = "[client]\nuser=" . $q($db['DB_USER']) . "\npassword=" . $q($db['DB_PASSWORD']) . "\nhost=" . $q($host) . "\n";
    if ($port !== null) {
        $ini .= "port=$port\n";
    }
    if ($socket !== null) {
        $ini .= 'socket=' . $q($socket) . "\n";
    }
    file_put_contents($cnf, $ini);
    $cmd = sprintf(
        '%s --defaults-extra-file=%s %s > %s 2>/dev/null',
        escapeshellarg($bin),
        escapeshellarg($cnf),
        escapeshellarg($db['DB_NAME']),
        escapeshellarg($sqlPath)
    );
    $rc = 1;
    $o = array();
    exec($cmd, $o, $rc);
    unlink($cnf);
    if ($rc !== 0 || !is_file($sqlPath)) {
        return false;
    }
    $size = filesize($sqlPath);
    $fh = fopen($sqlPath, 'rb');
    if ($fh === false) {
        return false;
    }
    fseek($fh, max(0, $size - 512));
    $tail = (string) fread($fh, 512);
    fclose($fh);
    return strpos($tail, '-- Dump completed') !== false;
}

/**
 * Gzip $src into $dst in 1 MB chunks (no whole-file read). Returns success.
 */
function wp_ops_gzip_file($src, $dst) {
    $in = fopen($src, 'rb');
    $gz = gzopen($dst, 'wb9');
    if ($in === false || $gz === false) {
        return false;
    }
    while (!feof($in)) {
        $chunk = fread($in, 1048576);
        if ($chunk === false || gzwrite($gz, $chunk) === false) {
            return false;
        }
    }
    fclose($in);
    return gzclose($gz);
}

// Run only when executed directly (web SAPI with this file as the script),
// never when included from the test suite.
if (isset($_SERVER['SCRIPT_FILENAME']) && realpath($_SERVER['SCRIPT_FILENAME']) === __FILE__) {
    if (!isset($_GET['token']) || !hash_equals('__TOKEN__', $_GET['token'])) {
        http_response_code(403);
        exit('forbidden');
    }

    // Single use: remove this payload once the request ends, whatever the
    // outcome, so a failed FTP cleanup cannot leave a live endpoint behind.
    register_shutdown_function(function () { @unlink(__FILE__); });

    $db = wp_ops_read_wp_config(__DIR__ . '/wp-config.php');
    if ($db === null) {
        http_response_code(500);
        exit('wp-config.php not readable or missing DB constants');
    }

    $out = __FILE__ . '.sql.gz';
    $ok = false;

    // Preferred: mysqldump through the shell (needs exec/shell_exec enabled).
    // The raw SQL goes to the system temp dir, never the docroot, and only a
    // verified-complete dump is gzipped into place.
    if (function_exists('exec') && function_exists('shell_exec')) {
        $bin = trim((string) shell_exec('command -v mysqldump 2>/dev/null'));
        if ($bin !== '') {
            $tmp = tempnam(sys_get_temp_dir(), 'wpopsql');
            if ($tmp !== false) {
                $ok = wp_ops_dump_mysqldump($db, $bin, $tmp) && wp_ops_gzip_file($tmp, $out);
                unlink($tmp);
            }
        }
    }

    // Fallback: streamed PDO dump (works where exec is disabled, which is most
    // shared hosts). Unbuffered so rows arrive one at a time.
    if (!$ok) {
        try {
            $dsn = 'mysql:host=' . $db['DB_HOST'] . ';dbname=' . $db['DB_NAME'] . ';charset=utf8mb4';
            $pdo = new PDO($dsn, $db['DB_USER'], $db['DB_PASSWORD'], array(
                PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
                PDO::MYSQL_ATTR_USE_BUFFERED_QUERY => false,
            ));
            $gz = gzopen($out, 'wb9');
            if ($gz === false) {
                throw new RuntimeException('could not open dump for writing');
            }
            wp_ops_dump_pdo($pdo, function ($chunk) use ($gz) { gzwrite($gz, $chunk); });
            $ok = gzclose($gz);
        } catch (Exception $e) {
            $ok = false;
        }
    }

    if (!$ok) {
        if (is_file($out)) {
            unlink($out); // never leave a partial dump in the docroot
        }
        http_response_code(500);
        exit('dump failed');
    }

    header('Content-Type: text/plain');
    echo 'OK ' . basename($out) . ' ' . filesize($out) . ' bytes gzipped';
}
