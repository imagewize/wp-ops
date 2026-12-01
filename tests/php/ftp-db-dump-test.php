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

echo $failures === 0 ? "\nall assertions passed\n" : "\n$failures assertion(s) failed\n";
exit($failures === 0 ? 0 : 1);
