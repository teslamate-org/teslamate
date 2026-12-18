//! The database layer: the only module that talks to PostgreSQL.
//!
//! It is also the only module that uses the database driver, sqlx (with
//! jiff-sqlx for dates and times). No public item here names a type of the
//! driver, so replacing the driver changes this module and nothing that
//! calls it.

pub mod close_drive;
pub mod drives;
pub mod vampire_drain;

#[cfg(test)]
mod tests;
mod types;

use sqlx::{
    PgPool,
    postgres::{PgConnectOptions, PgPoolOptions, PgSslMode},
};

use crate::config;

/// The type of NUMERIC values. Re-exported from the driver, so that its
/// version always matches the one the driver decodes into.
pub use sqlx::types::BigDecimal;

/// A pool of connections to the database, from [`connect`].
#[derive(Clone, Debug)]
pub struct Pool(PgPool);

/// Why a call into this module failed.
#[derive(Debug, thiserror::Error)]
pub enum Error {
    /// The drive to close does not exist.
    #[error("drive {drive_id} does not exist")]
    DriveNotFound { drive_id: i32 },
    /// Anything else: the database is unreachable, a query failed, or a
    /// value fits neither its column nor its Rust type. The cause is the
    /// driver's error, boxed so that this type does not name it.
    #[error(transparent)]
    Database(Box<dyn std::error::Error + Send + Sync>),
}

impl From<sqlx::Error> for Error {
    fn from(error: sqlx::Error) -> Self {
        Self::Database(Box::new(error))
    }
}

impl From<jiff::Error> for Error {
    fn from(error: jiff::Error) -> Self {
        Self::Database(Box::new(error))
    }
}

/// Opens a connection pool to the database in `config` and checks that it
/// can connect.
///
/// # Errors
///
/// Fails if no connection to the database can be established.
pub async fn connect(config: &config::Database) -> Result<Pool, Error> {
    let pool = PgPoolOptions::new()
        .connect_with(connect_options(config))
        .await?;
    Ok(Pool(pool))
}

/// TLS is off, like in the Elixir app while `DATABASE_SSL` is unset; sqlx is
/// built without a TLS backend until that variable is supported. Neither it
/// nor the other `DATABASE_*` variables missing from [`config::Database`]
/// are supported yet.
fn connect_options(config: &config::Database) -> PgConnectOptions {
    // sqlx has no constructor that ignores the libpq `PG*` environment
    // variables; every option set here overrides its variable.
    PgConnectOptions::new_without_pgpass()
        .host(&config.host)
        .port(config.port)
        .username(&config.user)
        .password(config.pass.as_str())
        .database(&config.name)
        .ssl_mode(PgSslMode::Disable)
}
