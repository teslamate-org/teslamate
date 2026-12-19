//! The test database: a Postgres database migrated to the current schema
//! (the Ecto migrations in `elixir/priv/repo/migrations`), configured like
//! the app via `DATABASE_USER`, `DATABASE_PASS`, `DATABASE_HOST`,
//! `DATABASE_PORT` and `DATABASE_NAME`. The tests that need it are ignored
//! by default; run them with `cargo test -- --ignored`, or all tests and
//! the migration with `nix run .#rust-database-tests` from the project
//! root.

use std::error::Error;

use clap::Parser;
use sqlx::{Postgres, Transaction};

use crate::{
    config,
    db::{self, Pool},
};

pub type Result<T> = std::result::Result<T, Box<dyn Error>>;

/// The database settings, read from the environment like the app does.
#[derive(Parser)]
struct Env {
    #[command(flatten)]
    database: config::Database,
}

/// A pool of connections to the configured database.
pub async fn pool() -> Result<Pool> {
    let database = Env::try_parse_from(["test"])
        .map_err(|e| format!("configure the test database with DATABASE_*: {e}"))?
        .database;
    Ok(db::connect(&database).await.map_err(|e| {
        format!(
            "cannot connect to database {:?} on {}:{}: {e}",
            database.name, database.host, database.port
        )
    })?)
}

/// The key of the advisory lock that [`transaction`] takes. Arbitrary; it
/// only has to be the same for every test.
const LOCK_KEY: i64 = 5881;

/// A transaction on the configured database. Dropping it, e.g. when an
/// assertion fails, rolls it back, so the database is unchanged afterwards.
///
/// Only one such transaction is open at a time, also across processes: the
/// tests insert rows with the same ids and run concurrently. Without the
/// lock, the order in which they wait for each other would depend on the
/// order of their inserts, and an unlucky one would end in a deadlock.
pub async fn transaction() -> Result<Transaction<'static, Postgres>> {
    let pool = pool().await?;
    let mut transaction = pool.0.begin().await?;
    // Waits until no other transaction holds the lock, and releases it
    // when this transaction ends.
    sqlx::query("SELECT pg_advisory_xact_lock($1)")
        .bind(LOCK_KEY)
        .execute(&mut *transaction)
        .await?;
    Ok(transaction)
}
