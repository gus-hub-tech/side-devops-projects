const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createDb, readConfig } = require('../db');

const PG_VARS = [
  'PGHOST',
  'PGPORT',
  'PGUSER',
  'PGPASSWORD',
  'PGDATABASE',
  'PGSSLMODE',
  'PGPOOL_MAX',
  'PGCONNECT_TIMEOUT_MS',
  'PGIDLE_TIMEOUT_MS',
];

const DB_ENV = {
  PGHOST: 'db.example.internal',
  PGPORT: '5432',
  PGUSER: 'webapp',
  PGPASSWORD: 'secret',
  PGDATABASE: 'webapp',
  PGSSLMODE: 'require',
};

test('createDb defaults to process.env and the real pg pool', async () => {
  const saved = {};
  for (const key of PG_VARS) {
    saved[key] = process.env[key];
    delete process.env[key];
  }

  try {
    const client = createDb();

    assert.equal(client.configured, false);
    assert.deepEqual(await client.check(), { status: 'not-configured' });
    await client.close();
  } finally {
    for (const key of PG_VARS) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
  }
});

test('readConfig reports not-configured without database variables', () => {
  const config = readConfig({});

  assert.equal(config.configured, false);
  assert.equal(config.poolConfig.port, 5432);
  assert.equal(config.poolConfig.max, 5);
  assert.equal(config.poolConfig.ssl, undefined);
});

test('readConfig reads the PG variables and enables TLS', () => {
  const config = readConfig({ ...DB_ENV, PGPORT: '6432', PGPOOL_MAX: '9' });

  assert.equal(config.configured, true);
  assert.equal(config.poolConfig.host, 'db.example.internal');
  assert.equal(config.poolConfig.port, 6432);
  assert.equal(config.poolConfig.user, 'webapp');
  assert.equal(config.poolConfig.password, 'secret');
  assert.equal(config.poolConfig.database, 'webapp');
  assert.equal(config.poolConfig.max, 9);
  assert.deepEqual(config.poolConfig.ssl, { rejectUnauthorized: false });
});

test('readConfig with verify-full keeps certificate verification on', () => {
  const config = readConfig({ ...DB_ENV, PGSSLMODE: 'verify-full' });

  assert.deepEqual(config.poolConfig.ssl, { rejectUnauthorized: true });
});

test('an unconfigured client never opens a connection', async () => {
  class ExplodingPool {
    constructor() {
      throw new Error('pool must not be created');
    }
  }

  const client = createDb({ env: {}, PoolClass: ExplodingPool });

  assert.equal(client.configured, false);
  assert.deepEqual(await client.check(), { status: 'not-configured' });
  await client.close(); // no pool: resolves without calling end()
});

test('check reports up, query delegates, and close ends the pool once', async () => {
  const calls = [];

  class FakePool {
    constructor(config) {
      this.config = config;
      calls.push(['constructor', config]);
    }

    async query(sql, params) {
      calls.push(['query', sql, params]);
      if (sql === 'SELECT 1') return { rows: [{ '?column?': 1 }] };
      return { rows: [{ version: 'PostgreSQL 16.4' }] };
    }

    async end() {
      calls.push(['end']);
    }
  }

  const client = createDb({ env: DB_ENV, PoolClass: FakePool });
  const health = await client.check();

  assert.equal(client.configured, true);
  assert.equal(health.status, 'up');
  assert.equal(typeof health.latencyMs, 'number');

  const result = await client.query('SELECT version()', ['ignored']);
  assert.equal(result.rows[0].version, 'PostgreSQL 16.4');

  // The pool is created once and reused.
  assert.equal(calls.filter(([kind]) => kind === 'constructor').length, 1);

  await client.close();
  await client.close(); // second close is a no-op
  assert.equal(calls.filter(([kind]) => kind === 'end').length, 1);
});

test('check reports down and logs the error without leaking the password', async () => {
  const logged = [];

  class FailingPool {
    async query() {
      const err = new Error('connect ECONNREFUSED');
      err.code = 'ECONNREFUSED';
      throw err;
    }

    async end() {}
  }

  const client = createDb({
    env: DB_ENV,
    PoolClass: FailingPool,
    logger: { error: (message) => logged.push(message) },
  });

  const health = await client.check();

  assert.equal(health.status, 'down');
  assert.equal(health.error, 'ECONNREFUSED');
  assert.equal(typeof health.latencyMs, 'number');
  assert.match(logged[0], /ECONNREFUSED/);
  assert.ok(!logged[0].includes('secret'));
});

test('a thrown error without a code still produces a status', async () => {
  class FailingPool {
    async query() {
      throw new Error('boom');
    }

    async end() {}
  }

  const client = createDb({
    env: DB_ENV,
    PoolClass: FailingPool,
    logger: { error: () => {} },
  });

  assert.deepEqual(
    { status: (await client.check()).status, error: (await client.check()).error },
    { status: 'down', error: 'ERROR' }
  );
});
