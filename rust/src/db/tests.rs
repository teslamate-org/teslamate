//! The tests of the database layer.
//!
//! Those in the submodules need a database and are ignored without one;
//! `database` says what they need and how to run them. They are part of
//! this module because they use the driver themselves: for the fixtures,
//! for the reference queries, and to run a port in a transaction that is
//! rolled back.

mod close_drive;
mod common;
mod contracts;
mod database;
mod drives;
mod pool;
mod vampire_drain;

use sqlx::postgres::PgSslMode;

use super::connect_options;
use crate::config;

#[test]
fn connects_as_configured_without_tls() {
    let options = connect_options(&config::Database {
        user: "user".to_owned(),
        pass: "pass".to_owned().into(),
        host: "host".to_owned(),
        port: 7000,
        name: "name".to_owned(),
    });
    assert_eq!(options.get_host(), "host");
    assert_eq!(options.get_port(), 7000);
    assert_eq!(options.get_username(), "user");
    assert_eq!(options.get_database(), Some("name"));
    assert!(matches!(options.get_ssl_mode(), PgSslMode::Disable));
}
