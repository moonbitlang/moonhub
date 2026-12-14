# PostgreSQL backend

MoonHub selects PostgreSQL when `MOONHUB_POSTGRES_CONFIG` points to this JSON
configuration. The Web process, SSH authentication, Git hooks, and operator
commands use the same configuration.

```json
{
  "host": "postgres.internal.example",
  "port": 5432,
  "user": "moonhub",
  "database": "moonhub",
  "password": "replace-with-the-database-password",
  "root_certificate": "/run/moonhub/postgres-root.crt"
}
```

Use PostgreSQL 16 or later with ICU enabled and a database dedicated to MoonHub.
Store the configuration with the same access controls used for other MoonHub
secrets. The optional `root_certificate` selects a private trust root. TLS and
hostname verification are enabled by default. For a disposable loopback server,
the JSON can include `"tls": false`.

For Docker, put the JSON in `postgres.json` in a host directory and its
optional trust root in `root.crt`. Export `MOONHUB_POSTGRES_CONFIG_DIR` and
add `-f deploy/compose.postgres.yaml` to the project's Compose files.
`deploy/deploy.sh` includes this overlay when the directory is configured.
Ship the new release on the existing backend first, then perform the data
cutover manually. Starting the Web process on an empty PostgreSQL database
sets up the current schema and its triggers. Existing databases on schemas 68
through 75 upgrade to schema 76 on startup. Access-token permission sets are
stored alongside their original permission values so existing credentials
retain their behavior. Mirrors keep their previous full scope until a branch is
selected. Schema 74 adds indexes for commit lookups on merge requests,
revisions and workflow runs.

Building the schema 74 indexes during startup scans these tables and can block
writes. Before rollout, measure build time, lock waits and disk growth on a
production-sized copy. Allow for this time during deployment and keep a
pre-upgrade backup for recovery.

Schema 76 adds branch merge-queue settings, durable queue entries and candidate
groups. Existing rules start with the queue disabled. Existing workflow runs
retain an empty merge-group association.

The initial PostgreSQL backend preserves existing read-modify-write ordering
with a transaction-scoped advisory lock shared by MoonHub and the deployment
commands. Display reads use a repeatable read, read-only snapshot without that
lock. SQLite remains available while preparing the cutover. PostgreSQL
support requires a separate database backup and restore procedure in addition
to the Docker data volume. Take a PostgreSQL backup at the same recovery point
as the Web and SSH volume backup. Restore PostgreSQL into a database dedicated
to the recovered instance before running the volume restore. Pass
`--postgres-config-dir /private/path/to/restored-postgres` to the restore
command with the same file layout as the Compose configuration directory.
Production should remain on SQLite until the dataset and recovery procedure
have been rehearsed.

Run the PostgreSQL integration checks with `bash scripts/postgres-backend-test.sh`.

## Manual SQLite import

1. For the cutover, pause Runner intake and drain active work. Stop all
   SQLite writers, including Web, SSH and Git hooks. Keep a full backup of the
   deployment and its Git and file stores. Create a consistent SQLite snapshot
   using SQLite's backup command. The importer accepts schemas 72 through 76
   and creates schema 76. Versions 73 and 74 add indexes, schema 75 adds token
   permission sets, and schema 76 adds the merge queue. If the deployed SQLite
   schema is earlier than 72, upgrade a separate copy with the matching MoonHub
   initializer before importing it.
2. Create an empty PostgreSQL database owned by the MoonHub database role.
   Leave Web and SSH stopped until the migration commits. From the checkout,
   with Node.js 24 and the destination configuration above, run:

   ```sh
   npm ci --prefix deploy
   umask 077
   node - /path/to/moonhub.db /private/backup/moonhub.sqlite <<'JS'
   const fs = require('node:fs');
   const { DatabaseSync, backup } = require('node:sqlite');
   const [, , source, destination] = process.argv;
   fs.closeSync(fs.openSync(destination, 'wx', 0o600));
   const db = new DatabaseSync(source, {readOnly: true});
   backup(db, destination).finally(() => db.close()).catch(error => {
     console.error(error.message);
     process.exitCode = 1;
   });
   JS
   node scripts/migrate-sqlite-to-postgres.cjs /private/backup/moonhub.sqlite /private/config/postgres.json
   ```

   Protect the backup and its parent directory from other users. The importer
   reads the SQLite snapshot in a read transaction and checks its integrity,
   version and foreign keys. It checks the table and column names, the stored
   values and the row counts. It installs foreign keys, indexes, views and
   triggers and publishes the schema version only after all data is loaded.
   A failure before commit leaves the destination empty and safe to retry.
3. Use the import summary and validate the running application on the imported
   data. Exercise Web login, SSH authentication and clone, a test push, and a
   Runner claim. Use a network-isolated copy for rehearsal with real production
   secrets so its background workers cannot send mail or webhooks, contact
   mirrors, or receive production Runner traffic.
4. Enable writes after the application and data checks pass. Before that
   point, the old Web and SSH containers and the SQLite backup can be restored
   as a unit. After PostgreSQL accepts writes, recover PostgreSQL or reconcile
   those writes before returning to SQLite.
