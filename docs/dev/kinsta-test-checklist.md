# Kinsta test checklist

**Status:** Open for volunteers. wp-ops has no Kinsta account, so a Kinsta preset
(see [any-host-adapters.md](any-host-adapters.md), adapter 6) waits on someone who
does. If you run a site on Kinsta and can spare ten minutes, this is what is
needed. Nothing here writes to your site.

Replace `HOST`, `PORT`, `USER` and the path with your own values. Kinsta shows
them in MyKinsta under the site's **Info** tab, in the SFTP/SSH section. Do not
paste passwords, private keys or database credentials.

## 1. Connect

Add an alias to `~/.ssh/config`:

```
Host kinsta-test
  HostName HOST
  Port PORT
  User USER
  IdentityFile ~/.ssh/id_ed25519
```

```bash
ssh kinsta-test 'echo connected; pwd; ls'
```

Report: did it connect, and what are `pwd` and `ls`?

## 2. Layout and WP-CLI

```bash
ssh kinsta-test 'ls -d /www/*/public 2>/dev/null; which wp php; wp --info | head -12'
ssh kinsta-test 'cd /www/*/public && wp core version && wp option get siteurl'
```

Report: the WordPress root path (swap the site name for `SITE`), whether `wp` and
`php` are on the PATH, and the WP-CLI and PHP versions.

## 3. wp-ops registry entry

```json
"production": { "sshHost": "kinsta-test", "remotePath": "/www/SITE/public", "url": "https://example.com" }
```

With that in `config/sites.json`, use the MCP `db_backup` tool,
or by hand:

```bash
ssh kinsta-test 'cd /www/SITE/public && wp db export - | gzip' > kinsta-test.sql.gz
gzip -t kinsta-test.sql.gz && echo OK
```

Report: did the export work, and is the file a valid gzip?

## 4. Uploads and rsync

```bash
ssh kinsta-test 'ls /www/SITE/public/wp-content/uploads | head'
rsync -n -e ssh -av kinsta-test:/www/SITE/public/wp-content/uploads/ /tmp/kinsta-uploads/ | tail -5
```

`-n` is a dry run: nothing is copied. Report: whether rsync is available on both
ends and whether the dry run lists files.

## 5. Logs

```bash
ssh kinsta-test 'ls -la /www/SITE/logs 2>&1 | head; ls /var/log 2>&1 | head'
```

Report: whether any access or error log is readable over SSH, or whether logs are
only in MyKinsta. This decides whether `monitor` can ever work on Kinsta.

## Send it back

Open an issue on [imagewize/wp-ops](https://github.com/imagewize/wp-ops/issues) titled
"Kinsta test results" with the output of each step, minus anything private.
