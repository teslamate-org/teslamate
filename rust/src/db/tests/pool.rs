//! Runs the public functions, which take a [`Pool`](crate::db::Pool),
//! against the database. The other tests call the inner `_on` variants in a
//! transaction that they roll back; this one covers the step from the pool
//! to them. It writes nothing: it reads for a car, and closes a drive, that
//! do not exist. So it shows that the calls run and how they fail, not
//! that rows pass through, and `close_drive` never commits here.
//!
//! See `database` for what the test needs.

use jiff::Timestamp;

use super::database::{self, Result};
use crate::{
    db::{BigDecimal, Error, close_drive, drives, vampire_drain},
    settings::{LengthUnit, PreferredRange, TemperatureUnit},
};

/// No car has this id: ids come from a sequence that starts at 1, and the
/// other tests insert ids far above this one.
const NO_CAR: i16 = i16::MIN;

/// No drive has this id, for the same reasons.
const NO_DRIVE: i32 = i32::MIN;

#[tokio::test]
#[ignore = "needs a Postgres database, see src/db/tests/database.rs; fails without one"]
async fn public_functions_run_on_a_pool() -> Result<()> {
    let pool = database::pool().await?;
    let from: Timestamp = "2024-01-01T00:00:00Z".parse()?;
    let to: Timestamp = "2024-12-31T00:00:00Z".parse()?;

    let parked = vampire_drain::fetch(
        &pool,
        &vampire_drain::Params {
            car_id: NO_CAR,
            from,
            to,
            min_duration_hours: 6,
            preferred_range: PreferredRange::Rated,
            length_unit: LengthUnit::Km,
        },
    )
    .await?;
    assert_eq!(parked, []);

    let listed = drives::fetch(
        &pool,
        &drives::Params {
            car_id: NO_CAR,
            from,
            to,
            length_unit: LengthUnit::Km,
            temperature_unit: TemperatureUnit::Celsius,
            preferred_range: PreferredRange::Rated,
            min_distance: BigDecimal::from(0),
            min_speed: BigDecimal::from(0),
            geofences: drives::Geofences::All,
            location: None,
            efficiency: drives::Efficiency::SlopeAdjusted,
            sort: None,
        },
    )
    .await?;
    assert_eq!(listed, []);

    let outcome = close_drive::close_drive(&pool, NO_DRIVE).await;
    assert!(
        matches!(outcome, Err(Error::DriveNotFound { drive_id: NO_DRIVE })),
        "{outcome:?}"
    );
    Ok(())
}
