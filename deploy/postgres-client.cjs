const { readFileSync } = require('node:fs');
const { Client } = require('pg');

async function openPostgres(configPath, { statementTimeout = 15000 } = {}) {
  if (!configPath) throw new Error('MOONHUB_POSTGRES_CONFIG is required');
  const config = JSON.parse(readFileSync(configPath, 'utf8'));
  if (config.schema != null && (typeof config.schema !== 'string' || !/^[a-z_][a-z0-9_]{0,62}$/.test(config.schema))) {
    throw new Error('Invalid PostgreSQL schema name');
  }
  const client = new Client({
    options: config.schema ? '-c search_path=' + config.schema : undefined,
    host: config.host,
    port: config.port ?? 5432,
    user: config.user,
    database: config.database,
    password: config.password,
    ssl: config.tls === false ? false : {
      rejectUnauthorized: true,
      ca: config.root_certificate ? readFileSync(config.root_certificate) : undefined,
    },
    connectionTimeoutMillis: 5000,
    statement_timeout: statementTimeout,
    application_name: 'moonhub-deploy',
  });
  try {
    await client.connect();
  } catch (error) {
    await client.end();
    throw error;
  }
  return client;
}

async function openDeploymentPostgres(configPath, readOnly) {
  const client = await openPostgres(configPath);
  return {
    async exec(sql) {
      if (sql === 'BEGIN' && readOnly) {
        await client.query('BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY');
      } else {
        await client.query(sql);
      }
    },
    prepare(sql) {
      // Deployment queries use positional placeholders and contain no literal ?.
      let index = 0;
      const text = sql.replaceAll('?', () => '$' + ++index);
      let bigInts = false;
      const execute = async values => {
        const result = await client.query(text, values);
        for (const field of result.fields) {
          if (field.dataTypeID !== 20) continue;
          for (const row of result.rows) {
            if (row[field.name] === null) continue;
            const value = BigInt(row[field.name]);
            const number = Number(value);
            row[field.name] = bigInts || !Number.isSafeInteger(number) ? value : number;
          }
        }
        return result.rows;
      };
      return {
        setReadBigInts(value) { bigInts = value; },
        async get(...values) { return (await execute(values))[0]; },
        all(...values) { return execute(values); },
        async run(...values) { await execute(values); },
      };
    },
    close() { return client.end(); },
  };
}

module.exports = { openDeploymentPostgres, openPostgres };
