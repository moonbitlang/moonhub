'use strict';

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { randomUUID } = require('node:crypto');
const { Worker, MessageChannel, receiveMessageOnPort, parentPort, workerData } = require('node:worker_threads');

// CLI tests run synchronous subprocesses and poll state between invocations.
// Keep pg on its own event loop so these tests can also hold a transaction.
if (workerData?.postgresFixture) {
  const clients = new Map();
  parentPort.on('message', async ({ id, config, method, sql, args, signal, reply }) => {
    let result;
    try {
      if (method === 'open') {
        const { openPostgres } = require('../../deploy/postgres-client.cjs');
        clients.set(id, await openPostgres(config));
      } else if (method === 'close') {
        await clients.get(id).end();
        clients.delete(id);
      } else {
        const response = await clients.get(id).query(sql, args);
        // Only transfer data, not pg's parser functions, across the worker boundary.
        const data = ({ rows, rowCount }) => ({ rows, rowCount });
        result = Array.isArray(response) ? response.map(data) : data(response);
      }
      reply.postMessage({ result });
    } catch (error) {
      reply.postMessage({ error });
    } finally {
      reply.close();
      Atomics.store(signal, 0, 1);
      Atomics.notify(signal, 0);
    }
  });
}

let worker;
function request(message) {
  if (!worker) {
    worker = new Worker(__filename, { workerData: { postgresFixture: true } });
    worker.unref();
  }
  const { port1, port2 } = new MessageChannel();
  const signal = new Int32Array(new SharedArrayBuffer(4));
  worker.postMessage({ ...message, signal, reply: port2 }, [port2]);
  try {
    if (Atomics.wait(signal, 0, 0, 30000) === 'timed-out') throw new Error('PostgreSQL fixture timed out');
    const { error, result } = receiveMessageOnPort(port1).message;
    if (error) throw error;
    return result;
  } finally { port1.close(); }
}

class PostgresFixture {
  #id = randomUUID();
  constructor(config) { request({ id: this.#id, method: 'open', config }); }
  query(sql, args) { return request({ id: this.#id, method: 'query', sql, args }); }
  // Direct inserts bypass the allocators. Mirror migrate-83-to-84.sql without
  // reusing numbers that have since been deleted from the fixture.
  seedNumberedRows(write) {
    this.query('BEGIN');
    try {
      write();
      this.query(`
        INSERT INTO issue_counter (scope_id, last_number)
        SELECT repository_id, MAX(number) FROM issue GROUP BY 1
        ON CONFLICT (scope_id) DO UPDATE SET last_number = GREATEST(issue_counter.last_number, EXCLUDED.last_number);
        INSERT INTO merge_request_counter (scope_id, last_number)
        SELECT repository_id, MAX(number) FROM merge_request GROUP BY 1
        ON CONFLICT (scope_id) DO UPDATE SET last_number = GREATEST(merge_request_counter.last_number, EXCLUDED.last_number);
        INSERT INTO pipeline_run_counter (scope_id, last_number)
        SELECT repository_id, MAX(number) FROM pipeline_run GROUP BY 1
        ON CONFLICT (scope_id) DO UPDATE SET last_number = GREATEST(pipeline_run_counter.last_number, EXCLUDED.last_number);
        INSERT INTO run_attempt_counter (scope_id, last_number)
        SELECT COALESCE(public_run_id, id), MAX(run_attempt) FROM pipeline_run GROUP BY 1
        ON CONFLICT (scope_id) DO UPDATE SET last_number = GREATEST(run_attempt_counter.last_number, EXCLUDED.last_number);
        INSERT INTO job_attempt_counter (scope_id, last_number)
        SELECT job_id, MAX(number) FROM pipeline_job_attempt GROUP BY 1
        ON CONFLICT (scope_id) DO UPDATE SET last_number = GREATEST(job_attempt_counter.last_number, EXCLUDED.last_number);
      `);
      this.query('COMMIT');
    } catch (error) {
      this.query('ROLLBACK');
      throw error;
    }
  }
  close() { request({ id: this.#id, method: 'close' }); }
}

// Never fall back to an operator's application credentials. Only the random
// schema is disposable. Child processes receive its private configuration.
function createTestDatabase({ previewDir, testContext, keep = process.env.MOONHUB_KEEP_PREVIEW === '1' } = {}) {
  const directory = keep ? previewDir : undefined;
  const source = process.env.MOONHUB_TEST_POSTGRES_CONFIG;
  if (!source) throw new Error('Set MOONHUB_TEST_POSTGRES_CONFIG to a disposable PostgreSQL database');
  const schema = 'test_' + randomUUID().replaceAll('-', '');
  const config = { ...JSON.parse(fs.readFileSync(source, 'utf8')), schema };
  const dir = directory ?? fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-postgres-'));
  const file = path.join(dir, 'postgres.json');
  fs.writeFileSync(file, JSON.stringify(config), { mode: 0o600, flag: 'wx' });
  try {
    const db = new PostgresFixture(source);
    try { db.query('CREATE SCHEMA ' + schema); } finally { db.close(); }
  } catch (error) {
    fs.unlinkSync(file);
    if (!directory) fs.rmdirSync(dir);
    throw error;
  }
  // Detached previews keep the schema and config across restarts.
  const cleanup = () => {
    const db = new PostgresFixture(file);
    try { db.query('DROP SCHEMA ' + schema + ' CASCADE'); }
    finally { db.close(); fs.rmSync(dir, { recursive: true }); }
  };
  if (!directory) {
    if (testContext) testContext.after(cleanup);
    else process.once('exit', cleanup);
  }
  return file;
}

// Run from the checkout so the candidate binary sees its migration SQL even
// when the web fixture uses a disposable working directory.
function migrateTestDatabase(binary, config) {
  execFileSync(path.resolve(binary), ['migrate', '--db', path.resolve(config)], {
    cwd: path.resolve(__dirname, '../..'), stdio: ['ignore', 'pipe', 'inherit'],
  });
}

module.exports = { createTestDatabase, migrateTestDatabase, PostgresFixture };
