<?php
/**
 * ftp-db-dump-test.php — dependency-free test for scripts/hosting/ftp-db-dump.php.
 *
 * Not part of the wp-ops binary: tests/ sits outside the go:embed list in
 * assets.go and outside the catalog walk, and assets_test.go pins that. Run
 * directly (CI job "php-tests" in .github/workflows/go-build.yml):
 *
 *   php tests/php/ftp-db-dump-test.php
 *
 * Exits 0 on success, 1 on any failed assertion. No PHPUnit — the payload must
 * stay dependency-free for locked-down shared hosts, so the test is too.
 */

$failures = 0;
function memory_reset_peak_usage_compat() {
    if (function_exists('memory_reset_peak_usage')) { memory_reset_peak_usage(); }
}
function check($label, $cond) {
    global $failures;
    if ($cond) {
        echo "ok   $label\n";
    } else {
        $failures++;
        echo "FAIL $label\n";
    }
}

$payload = dirname(__DIR__, 2) . '/scripts/hosting/ftp-db-dump.php';
check('payload exists', is_file($payload));

// Including the payload must NOT run the web entry point (SCRIPT_FILENAME is
// this test file, not the payload) and must not produce output or exit.
ob_start();
require $payload;
$inc_out = ob_get_clean();
check('include does not execute the entry point', $inc_out === '');
check('builder function defined', function_exists('wp_ops_build_dump_sql'));
check('config parser function defined', function_exists('wp_ops_read_wp_config'));

// --- config parser ---
$fixture = tempnam(sys_get_temp_dir(), 'wpconfig') . '.php';
file_put_contents($fixture, <<<'PHP'
<?php
define('DB_NAME', 'client_db');
define('DB_USER', 'client_user');
define('DB_PASSWORD', 'p\'a"ss');
define('DB_HOST', 'localhost:3306');
$table_prefix = 'wp_';
PHP
);
$db = wp_ops_read_wp_config($fixture);
check('parses DB_NAME', ($db['DB_NAME'] ?? null) === 'client_db');
check('parses quoted password with quotes', ($db['DB_PASSWORD'] ?? null) === "p'a\"ss");
check('parses DB_HOST with port', ($db['DB_HOST'] ?? null) === 'localhost:3306');
check('parses table_prefix', ($db['table_prefix'] ?? null) === 'wp_');
unlink($fixture);

$broken = tempnam(sys_get_temp_dir(), 'wpconfig') . '.php';
file_put_contents($broken, "<?php define('DB_NAME', 'x');\n");
check('missing constants return null', wp_ops_read_wp_config($broken) === null);
unlink($broken);
check('unreadable file returns null', wp_ops_read_wp_config('/nonexistent/wp-config.php') === null);

// --- mysqldump completeness check (fake mysqldump binaries) ---
check('mysqldump wrapper defined', function_exists('wp_ops_dump_mysqldump'));
$fakeDb = array('DB_NAME' => 'x', 'DB_USER' => 'u', 'DB_PASSWORD' => 'p"w\\d', 'DB_HOST' => 'localhost:3306');
function fake_mysqldump($body) {
    $f = tempnam(sys_get_temp_dir(), 'fakedump');
    file_put_contents($f, "#!/bin/sh\n" . $body . "\n");
    chmod($f, 0755);
    return $f;
}
$sqlOut = tempnam(sys_get_temp_dir(), 'fakesql');

$bin = fake_mysqldump("echo 'CREATE TABLE t (a int);'\necho '-- Dump completed on 2026-12-01'");
check('complete dump (exit 0 + trailer) is accepted', wp_ops_dump_mysqldump($fakeDb, $bin, $sqlOut) === true);
unlink($bin);

$bin = fake_mysqldump("echo 'CREATE TABLE t (a int);'\necho 'INSERT INTO t VALUES (1);'\nexit 2");
check('partial dump with non-zero exit is rejected', wp_ops_dump_mysqldump($fakeDb, $bin, $sqlOut) === false);
unlink($bin);

$bin = fake_mysqldump("echo 'CREATE TABLE t (a int);'\necho 'INSERT INTO t VALUES (1);'");
check('exit 0 without the trailer (killed/truncated) is rejected', wp_ops_dump_mysqldump($fakeDb, $bin, $sqlOut) === false);
unlink($bin);

$bin = fake_mysqldump("echo 'INSERT INTO posts VALUES (\'mysqldump: note -- Dump completed? no\');'\nexit 1");
check('error text inside data does not matter, exit code does', wp_ops_dump_mysqldump($fakeDb, $bin, $sqlOut) === false);
unlink($bin);

// Credentials must reach mysqldump via a 0600 option file, never argv.
$argLog = tempnam(sys_get_temp_dir(), 'argv');
$bin = fake_mysqldump(
    "echo \"\$@\" > " . escapeshellarg($argLog) . "\n" .
    "for a in \"\$@\"; do case \"\$a\" in --defaults-extra-file=*)\n" .
    "  f=\"\${a#--defaults-extra-file=}\"; cp \"\$f\" " . escapeshellarg($argLog . '.cnf') . "\n" .
    "  ls -l \"\$f\" | cut -c1-10 > " . escapeshellarg($argLog . '.mode') . "\n" .
    "esac; done\n" .
    "echo '-- Dump completed'"
);
wp_ops_dump_mysqldump($fakeDb, $bin, $sqlOut);
$argv_seen = file_get_contents($argLog);
$cnf_seen = is_file($argLog . '.cnf') ? file_get_contents($argLog . '.cnf') : '';
check('password is not on the mysqldump command line', strpos($argv_seen, 'p"w') === false && strpos($argv_seen, '--password') === false);
check('option file is mode 0600', trim((string) @file_get_contents($argLog . '.mode')) === '-rw-------');
check('option file carries the escaped password', strpos($cnf_seen, 'password="p\\"w\\\\d"') !== false);
check('option file splits host:port', strpos($cnf_seen, 'host="localhost"') !== false && strpos($cnf_seen, 'port=3306') !== false);
$leftover = glob(sys_get_temp_dir() . '/wpopscnf*');
check('option file is removed afterwards', count($leftover) === 0);
unlink($bin); foreach (glob($argLog . '*') as $g) { unlink($g); }
unlink($sqlOut);

// --- gzip helper ---
$src = tempnam(sys_get_temp_dir(), 'gzsrc');
file_put_contents($src, str_repeat("row of data\n", 200000)); // ~2.4 MB, spans chunks
$dst = $src . '.gz';
check('gzip helper succeeds', wp_ops_gzip_file($src, $dst) === true);
check('gzip output round-trips', gzdecode(file_get_contents($dst)) === file_get_contents($src));
unlink($src); unlink($dst);

// --- dump builder against in-memory SQLite ---
if (!in_array('sqlite', PDO::getAvailableDrivers())) {
    echo "SKIP pdo_sqlite not available\n";
    exit($failures > 0 ? 1 : 0);
}
$pdo = new PDO('sqlite::memory:');
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$pdo->exec('CREATE TABLE wp_posts (id INTEGER PRIMARY KEY, title TEXT NOT NULL, body TEXT)');
$pdo->exec("INSERT INTO wp_posts (id, title, body) VALUES (1, 'O''Brien', NULL)");
$pdo->exec("INSERT INTO wp_posts (id, title, body) VALUES (2, 'unicode ✓ é', 'line' || char(10) || 'break')");

$sql = wp_ops_build_dump_sql($pdo);

check('dump disables foreign key checks before any DROP', strpos($sql, 'SET FOREIGN_KEY_CHECKS=0;') !== false && strpos($sql, 'SET FOREIGN_KEY_CHECKS=0;') < strpos($sql, 'DROP TABLE'));
check('dump drops the table first', strpos($sql, 'DROP TABLE IF EXISTS `wp_posts`;') !== false);
check('dump contains CREATE TABLE', strpos($sql, 'CREATE TABLE wp_posts') !== false);
check('NULL stays NULL', strpos($sql, "VALUES ('1','O''Brien',NULL);") !== false);
check('single quotes are escaped by doubling', strpos($sql, "'O''Brien'") !== false);
check('unicode survives', strpos($sql, 'unicode ✓ é') !== false);
check('newline survives inside quoted value', strpos($sql, "line\nbreak") !== false);
check('dump re-enables foreign key checks', strrpos($sql, 'SET FOREIGN_KEY_CHECKS=1;') !== false);

// The dump must be loadable: replay it into a fresh database.
$pdo2 = new PDO('sqlite::memory:');
$pdo2->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$replay = preg_replace('/^SET FOREIGN_KEY_CHECKS=.*$/m', '', $sql);
$pdo2->exec($replay);
$rows = $pdo2->query('SELECT title, body FROM wp_posts ORDER BY id')->fetchAll(PDO::FETCH_NUM);
check('replayed dump has 2 rows', count($rows) === 2);
check('replayed row 1 title intact', ($rows[0][0] ?? null) === "O'Brien");
check('replayed row 1 body is NULL', $rows[0][1] === null);
check('replayed row 2 intact', ($rows[1][0] ?? null) === 'unicode ✓ é' && ($rows[1][1] ?? null) === "line\nbreak");

// --- streaming: memory stays flat regardless of database size ---
check('streaming dump function defined', function_exists('wp_ops_dump_pdo'));
$chunks = 0;
wp_ops_dump_pdo($pdo, function ($c) use (&$chunks) { $chunks++; });
check('writer is called per statement, not once with the whole dump', $chunks >= 5);

$big = new PDO('sqlite::memory:');
$big->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$big->exec('CREATE TABLE wp_options (id INTEGER PRIMARY KEY, v TEXT)');
$big->beginTransaction();
$ins = $big->prepare('INSERT INTO wp_options (v) VALUES (?)');
$blob = str_repeat('x', 1024);
for ($i = 0; $i < 40000; $i++) { $ins->execute(array($blob . $i)); }
$big->commit();
$gzPath = tempnam(sys_get_temp_dir(), 'bigdump') . '.gz';
$gz = gzopen($gzPath, 'wb1');
gc_collect_cycles();
$before = memory_get_usage();
memory_reset_peak_usage_compat();
wp_ops_dump_pdo($big, function ($c) use ($gz) { gzwrite($gz, $c); });
gzclose($gz);
$peakGrowth = memory_get_peak_usage() - $before;
$raw = strlen(gzdecode(file_get_contents($gzPath)));
check('large dump is complete (> 40 MB uncompressed)', $raw > 40 * 1024 * 1024);
check('peak memory growth stays under 8 MB for a ' . round($raw / 1048576) . ' MB dump (grew ' . round($peakGrowth / 1048576, 1) . ' MB)', $peakGrowth < 8 * 1048576);
unlink($gzPath);

echo $failures === 0 ? "\nall assertions passed\n" : "\n$failures assertion(s) failed\n";
exit($failures === 0 ? 0 : 1);
