#!/usr/bin/env node
'use strict';

const { DatabaseSync } = require('node:sqlite');
const fs = require('node:fs');
const path = require('node:path');
const { openPostgres } = require('../deploy/postgres-client.cjs');

const schemaVersion = 76n;
const schemaDir = path.join(__dirname, '../db/postgres');
const quote = name => '"' + name.replaceAll('"', '""') + '"';

function compatibleColumnDefault(table, column, sourceVersion) {
  if (table === 'access_token' && column === 'permission_set' && sourceVersion < 75n) {
    return 'NULL';
  }
  if (sourceVersion < 76n && table === 'pipeline_run' && column === 'merge_group_id') {
    return 'NULL';
  }
  if (sourceVersion < 76n && table === 'branch_rule') {
    return new Map([
      ['merge_queue', '0'],
      ['queue_build_concurrency', '5'],
      ['queue_timeout_minutes', '60'],
      ['queue_merge_method', "'merge'"],
      ['queue_minimum_batch', '1'],
      ['queue_maximum_batch', '1'],
      ['queue_batch_wait_minutes', '5'],
      ['queue_only_passing', '1'],
    ]).get(column) ?? null;
  }
  return null;
}

function compatibleAddedColumns(table, sourceVersion) {
  const columns = new Set();
  if (table === 'access_token' && sourceVersion < 75n) {
    columns.add('permission_set');
  }
  if (sourceVersion < 76n && table === 'pipeline_run') {
    columns.add('merge_group_id');
  }
  if (sourceVersion < 76n && table === 'branch_rule') {
    for (const column of [
      'merge_queue',
      'queue_build_concurrency',
      'queue_timeout_minutes',
      'queue_merge_method',
      'queue_minimum_batch',
      'queue_maximum_batch',
      'queue_batch_wait_minutes',
      'queue_only_passing',
    ]) {
      columns.add(column);
    }
  }
  return columns;
}

function isEmptyMergeQueueTable(table, sourceVersion) {
  return sourceVersion < 76n &&
    (table === 'merge_queue_entry' || table === 'merge_queue_group');
}

function statement(db, sql) {
  const query = db.prepare(sql);
  query.setReadBigInts(true);
  return query;
}

function valueForPostgres(value, type) {
  if (value === null) return null;
  if (type === 'bigint' && typeof value === 'bigint') return String(value);
  if (type === 'text' && typeof value === 'string' && !value.includes('\0')) return value;
  if (type === 'bytea' && value instanceof Uint8Array) return Buffer.from(value);
  throw new Error('value does not match the target PostgreSQL type ' + type);
}

async function copyTable(sqlite, pg, name, columns, sourceColumns, sourceVersion) {
  const table = quote(name);
  const names = columns.map(column => quote(column.column_name)).join(', ');
  const expressions = columns.map(({ column_name }) =>
    sourceColumns.has(column_name)
      ? quote(column_name)
      : compatibleColumnDefault(name, column_name, sourceVersion));
  const select = statement(sqlite, `SELECT ${expressions.join(', ')} FROM ${table}`);
  select.setReturnArrays(true);
  const batch = [];
  let bytes = 0;
  let copied = 0n;

  async function flush() {
    const values = batch.flat();
    const tuples = batch.map((_, row) => '(' + columns.map((_, column) =>
      '$' + (row * columns.length + column + 1)).join(', ') + ')');
    const inserted = await pg.query({
      text: `INSERT INTO ${table} (${names}) VALUES ${tuples.join(', ')} RETURNING ${names}`,
      values,
      rowMode: 'array',
    });
    // Verify the values PostgreSQL stored, including nulls and 64-bit numbers.
    const canonical = rows => rows.map(row => JSON.stringify(row)).sort();
    const expected = canonical(batch);
    const actual = canonical(inserted.rows);
    if (expected.length !== actual.length || expected.some((value, index) => value !== actual[index])) {
      throw new Error('stored PostgreSQL values differ from the SQLite snapshot');
    }
    copied += BigInt(inserted.rowCount);
    batch.length = 0;
    bytes = 0;
  }

  for (const source of select.iterate()) {
    const row = columns.map((column, index) => valueForPostgres(source[index], column.data_type));
    bytes += row.reduce((total, value) => total + (typeof value === 'string' ? Buffer.byteLength(value) : value?.length ?? 0), 0);
    batch.push(row);
    if (batch.length >= 200 || bytes >= 4 * 1024 * 1024) await flush();
  }
  if (batch.length) await flush();
  const { count } = (await pg.query(`SELECT count(*) FROM ${table}`)).rows[0];
  const sourceCount = statement(sqlite, `SELECT count(*) AS count FROM ${table}`).get().count;
  if (copied !== sourceCount || BigInt(count) !== sourceCount) throw new Error('row count differs from the SQLite snapshot');
  return copied;
}

async function resetIdentities(sqlite, pg, table, columns) {
  for (const { column_name } of columns.filter(column => column.is_identity === 'YES')) {
    const { max } = (await pg.query(`SELECT max(${quote(column_name)}) FROM ${quote(table)}`)).rows[0];
    const previous = statement(sqlite, 'SELECT seq FROM sqlite_sequence WHERE name=?').get(table)?.seq ?? 0n;
    const current = BigInt(max ?? 0);
    const final = current > previous ? current : previous;
    if (final >= 9223372036854775807n) throw new Error('identity sequence is exhausted');
    // False on an empty table makes its first generated ID 1.
    await pg.query('SELECT setval(pg_get_serial_sequence($1,$2),$3,$4)', [
      quote(table), column_name, String(final > 0n ? final : 1n), final > 0n,
    ]);
  }
}

async function migrate(snapshot, config) {
  const sqlite = new DatabaseSync(snapshot, { readOnly: true });
  let pg;
  let phase = 'SQLite verification';
  try {
    sqlite.exec('BEGIN');
    const version = statement(sqlite, 'PRAGMA user_version').get().user_version;
    // Versions 73 and 74 add indexes. Version 75 adds token permission sets.
    // Version 76 adds the merge queue.
    if (![72n, 73n, 74n, 75n, 76n].includes(version)) {
      throw new Error(`expected SQLite schema 72 through ${schemaVersion}, found ${version}`);
    }
    const integrity = sqlite.prepare('PRAGMA integrity_check').all();
    if (integrity.length !== 1 || integrity[0].integrity_check !== 'ok') throw new Error('SQLite integrity check failed');
    if (sqlite.prepare('PRAGMA foreign_key_check').get()) throw new Error('SQLite contains broken foreign keys');

    phase = 'PostgreSQL initialization';
    pg = await openPostgres(config, { statementTimeout: 0 });
    await pg.query('BEGIN');
    await pg.query('SET LOCAL search_path = public');
    await pg.query('SELECT pg_advisory_xact_lock(6430126808)');
    const { occupied } = (await pg.query(`
      SELECT EXISTS (
        SELECT 1 FROM pg_class WHERE relnamespace = 'public'::regnamespace
        UNION ALL SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace
        UNION ALL SELECT 1 FROM pg_collation WHERE collnamespace = 'public'::regnamespace
        UNION ALL SELECT 1 FROM pg_type WHERE typnamespace = 'public'::regnamespace
      ) AS occupied
    `)).rows[0];
    if (occupied) throw new Error('target public schema must be empty');
    const apply = file => pg.query(fs.readFileSync(path.join(schemaDir, file), 'utf8'));
    await apply('functions.sql');
    await apply('tables.sql');
    await apply('076_merge_queue.sql');

    phase = 'Schema comparison';
    const tables = sqlite.prepare(`
      SELECT name FROM sqlite_schema
      WHERE type='table' AND substr(name,1,7) <> 'sqlite_' ORDER BY name
    `).all().map(row => row.name);
    const columns = await pg.query(`
      SELECT table_name, column_name, data_type, is_identity
      FROM information_schema.columns WHERE table_schema='public'
      ORDER BY table_name COLLATE "C", ordinal_position
    `);
    const target = Map.groupBy(columns.rows, column => column.table_name);
    const unexpectedTargetTables = [...target.keys()].filter(table =>
      !tables.includes(table) && !isEmptyMergeQueueTable(table, version));
    if (unexpectedTargetTables.length || tables.some(table => !target.has(table))) {
      throw new Error('source and target table names differ');
    }

    let rows = 0n;
    for (const table of tables) {
      phase = 'Import of ' + table;
      const source = sqlite.prepare(`PRAGMA table_xinfo(${quote(table)})`).all();
      const destination = target.get(table);
      const sourceNames = new Set(source.map(column => column.name));
      const destinationNames = new Set(destination.map(column => column.column_name));
      const compatibleColumns = compatibleAddedColumns(table, version);
      const missingColumns = destination.filter(column =>
        !sourceNames.has(column.column_name) &&
        !compatibleColumns.has(column.column_name)
      );
      const unexpectedColumns = source.filter(column =>
        !destinationNames.has(column.name)
      );
      if (missingColumns.length || unexpectedColumns.length ||
          destination.length !== source.length + compatibleColumns.size) {
        throw new Error('source and target column names differ');
      }
      rows += await copyTable(sqlite, pg, table, destination, sourceNames, version);
      await resetIdentities(sqlite, pg, table, destination);
    }
    phase = 'Constraint and trigger installation';
    await apply('constraints.sql');
    await apply('triggers.sql');
    await apply('076_merge_queue_constraints.sql');
    await pg.query('CREATE TABLE moonhub_schema (version bigint PRIMARY KEY)');
    await pg.query('INSERT INTO moonhub_schema VALUES ($1)', [String(schemaVersion)]);
    phase = 'PostgreSQL commit';
    await pg.query('COMMIT');
    console.log(`Imported and verified ${rows} rows across ${tables.length} tables at schema ${schemaVersion}.`);
  } catch (error) {
    if (pg) await pg.query('ROLLBACK').catch(() => {});
    // Server diagnostics can include row data. Print the phase and SQLSTATE.
    throw new Error(`${phase}: ${/^[0-9A-Z]{5}$/.test(error.code ?? '') ? 'PostgreSQL SQLSTATE ' + error.code : error.message}`);
  } finally {
    try { if (pg) await pg.end(); } finally { sqlite.close(); }
  }
}

const [snapshot, config, ...extra] = process.argv.slice(2);
if (!snapshot || !config || extra.length) {
  console.error('Usage: node scripts/migrate-sqlite-to-postgres.cjs SQLITE_SNAPSHOT POSTGRES_CONFIG_JSON');
  process.exitCode = 2;
} else {
  migrate(snapshot, config).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
