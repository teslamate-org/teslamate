//! Port of the "Vampire Drain" table of the Grafana dashboard
//! `grafana/dashboards/vampire-drain.json`: how much range a car lost while
//! parked between two drives or charges.
//!
//! The SQL in `vampire_drain.sql` is the dashboard's, with the Grafana
//! variables turned into bind parameters; the file lists every deviation.
//! `src/db/tests/vampire_drain.rs` runs both against the same data and compares
//! the rows.

use jiff::Timestamp;
use sqlx::PgExecutor;

use super::{BigDecimal, Error, Pool, types};
use crate::settings::{LengthUnit, PreferredRange};

/// The dashboard's variables.
#[derive(Clone, Copy, Debug)]
pub struct Params {
    /// `$car_id`
    pub car_id: i16,
    /// `$__timeFilter(start_date)`: drives and charges that started between
    /// `from` and `to`, both included.
    pub from: Timestamp,
    pub to: Timestamp,
    /// `$duration`: only parked periods longer than this many hours.
    pub min_duration_hours: i32,
    /// `${preferred_range}`
    pub preferred_range: PreferredRange,
    /// `$length_unit`
    pub length_unit: LengthUnit,
}

/// One row of the dashboard table: a parked period.
///
/// Columns and Postgres types are the dashboard's; NUMERIC decodes to
/// `BigDecimal`, so no digit is lost. `range_diff` and `range_lost_per_hour`
/// are in [`Params::length_unit`]; the dashboard names them
/// `range_diff_km` etc. instead.
///
/// Every field is an `Option` because sqlx infers nullability from the query
/// plan, and through the CTEs, window functions and expressions here it
/// cannot prove any column non-null. Overriding that (`AS "end_date!"`)
/// would be a claim only checked at run time, so the inferred types stay.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    /// Start of the parked period in milliseconds since the epoch, rounded
    /// down to the second.
    pub start_date_ts: Option<BigDecimal>,
    /// End of the parked period in milliseconds since the epoch, rounded up
    /// to the second.
    pub end_date_ts: Option<BigDecimal>,
    pub start_date: Option<Timestamp>,
    pub end_date: Option<Timestamp>,
    /// Seconds
    pub duration: Option<BigDecimal>,
    /// Share of the period the car was asleep or offline, 0 to 1.
    pub standby: Option<BigDecimal>,
    /// Lost battery level in percentage points, zero or negative.
    pub soc_diff: Option<i32>,
    /// 1 if the battery level exceeded the usable battery level at the end
    /// (e.g. in the cold), else 0. The range columns are NULL then.
    pub has_reduced_range: Option<i32>,
    pub range_diff: Option<BigDecimal>,
    /// kWh
    pub consumption: Option<f64>,
    /// Watts
    pub avg_power: Option<f64>,
    pub range_lost_per_hour: Option<BigDecimal>,
}

/// The parked periods of the car in `params`, newest first.
///
/// # Errors
///
/// Fails if the query fails, e.g. because the database is unreachable.
pub async fn fetch(pool: &Pool, params: &Params) -> Result<Vec<Row>, Error> {
    fetch_on(&pool.0, params).await
}

/// [`fetch`] on any connection, so that the tests can run it in their
/// transaction.
pub(super) async fn fetch_on<'e>(
    executor: impl PgExecutor<'e>,
    params: &Params,
) -> Result<Vec<Row>, Error> {
    sqlx::query_file!(
        "src/db/vampire_drain.sql",
        params.car_id,
        types::to_column(params.from),
        types::to_column(params.to),
        params.min_duration_hours,
        // sqlx has no built-in mapping for the Postgres enums; `as` names
        // the Rust type to encode them with. Only the Rust type is checked
        // at compile time, not that it matches the Postgres enum.
        types::PreferredRange::from(params.preferred_range) as types::PreferredRange,
        types::LengthUnit::from(params.length_unit) as types::LengthUnit,
    )
    .fetch_all(executor)
    .await?
    .into_iter()
    .map(|row| {
        Ok(Row {
            start_date_ts: row.start_date_ts,
            end_date_ts: row.end_date_ts,
            start_date: types::from_nullable_column(row.start_date)?,
            end_date: types::from_nullable_column(row.end_date)?,
            duration: row.duration,
            standby: row.standby,
            soc_diff: row.soc_diff,
            has_reduced_range: row.has_reduced_range,
            range_diff: row.range_diff,
            consumption: row.consumption,
            avg_power: row.avg_power,
            range_lost_per_hour: row.range_lost_per_hour,
        })
    })
    .collect()
}
