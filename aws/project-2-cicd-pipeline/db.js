'use strict';

// db.js - PostgreSQL connection pool and health check.
//
// Connection details arrive as environment variables injected from Secrets
// Manager (see terraform/ecs.tf). Keeping this module free of startup side
// effects means tests can import it without a database: the pool is created on
// the first query, and nothing connects until then.

const { Pool } = require('pg');

const DEFAULTS = {
  port: 5432,
  max: 5,
  connectionTimeoutMillis: 5000,
  idleTimeoutMillis: 30000,
};

// Turn PG* variables into a node-postgres configuration. Host, user, and
// database must all be present; PGPASSWORD is checked by the server itself.
function readConfig(env = process.env) {
  const sslmode = String(env.PGSSLMODE || '').toLowerCase();
  const configured = Boolean(env.PGHOST && env.PGUSER && env.PGDATABASE);

  return {
    configured,
    sslmode,
    poolConfig: {
      host: env.PGHOST,
      port: Number(env.PGPORT || DEFAULTS.port),
      user: env.PGUSER,
      password: env.PGPASSWORD,
      database: env.PGDATABASE,
      max: Number(env.PGPOOL_MAX || DEFAULTS.max),
      connectionTimeoutMillis: Number(
        env.PGCONNECT_TIMEOUT_MS || DEFAULTS.connectionTimeoutMillis
      ),
      idleTimeoutMillis: Number(env.PGIDLE_TIMEOUT_MS || DEFAULTS.idleTimeoutMillis),
      // RDS supports TLS on every instance. "require" encrypts but does not
      // verify the CA (the RDS bundle is not shipped in the image); use
      // "verify-full" only after mounting the RDS CA certificate.
      ssl:
        sslmode === 'require' || sslmode === 'verify-full'
          ? { rejectUnauthorized: sslmode === 'verify-full' }
          : undefined,
    },
  };
}

// Factory rather than a module-wide singleton so tests can supply a fake pool.
function createDb({ env = process.env, PoolClass = Pool, logger = console } = {}) {
  const config = readConfig(env);
  let pool = null;

  function getPool() {
    if (!pool) pool = new PoolClass(config.poolConfig);
    return pool;
  }

  // Used by GET /health. A missing configuration is not an outage: local runs
  // and the test suite do not need a database.
  async function check() {
    if (!config.configured) return { status: 'not-configured' };

    const startedAt = Date.now();
    try {
      await getPool().query('SELECT 1');
      return { status: 'up', latencyMs: Date.now() - startedAt };
    } catch (err) {
      logger.error(`Database health check failed: ${err.message}`);
      return {
        status: 'down',
        error: err.code || 'ERROR',
        latencyMs: Date.now() - startedAt,
      };
    }
  }

  async function query(text, params) {
    return getPool().query(text, params);
  }

  async function close() {
    if (!pool) return;
    const current = pool;
    pool = null;
    await current.end();
  }

  return { configured: config.configured, check, query, close };
}

const db = createDb();

module.exports = { db, createDb, readConfig };
