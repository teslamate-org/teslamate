//! Port of the "Drive" table of the Grafana dashboard
//! `grafana/dashboards/drives.json`: the drives of a car, filtered by the
//! dashboard's variables, sortable by any column the table shows.
//!
//! The SQL in `drives.sql` is the dashboard's, with the Grafana variables
//! turned into bind parameters and a sort added; the file lists every
//! deviation. `src/db/tests/drives.rs` runs both against the same data and compares
//! the rows.

use jiff::Timestamp;
use sqlx::PgExecutor;

use super::{BigDecimal, Error, Pool, types};
use crate::settings::{LengthUnit, PreferredRange, TemperatureUnit};

/// The dashboard's `$geofence`: "All", or the drives that start or end in
/// one of the given geofences. An empty list matches no drive; Grafana
/// offers no empty selection.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Geofences {
    All,
    Any(Vec<i32>),
}

/// The dashboard's `$efficiency`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Efficiency {
    /// "slope-adjusted": the energy the distance needs at 100 % efficiency
    /// over the energy used, corrected for ascent and descent.
    SlopeAdjusted,
    /// "by distance": distance over range used.
    ByDistance,
}

impl Efficiency {
    /// The dashboard's value, which the SQL compares against.
    const fn as_str(self) -> &'static str {
        match self {
            Self::SlopeAdjusted => "slope-adjusted",
            Self::ByDistance => "by distance",
        }
    }
}

/// A column the dashboard table shows, to sort by.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SortKey {
    StartDate,
    StartAddress,
    EndAddress,
    DurationMin,
    Distance,
    StartBatteryLevel,
    EndBatteryLevel,
    OutsideTemp,
    SpeedAvg,
    SpeedMax,
    PowerMax,
    HasReducedRange,
    Efficiency,
    ConsumptionKwh,
    ConsumptionWhPerDistance,
}

impl SortKey {
    pub const ALL: [Self; 15] = [
        Self::StartDate,
        Self::StartAddress,
        Self::EndAddress,
        Self::DurationMin,
        Self::Distance,
        Self::StartBatteryLevel,
        Self::EndBatteryLevel,
        Self::OutsideTemp,
        Self::SpeedAvg,
        Self::SpeedMax,
        Self::PowerMax,
        Self::HasReducedRange,
        Self::Efficiency,
        Self::ConsumptionKwh,
        Self::ConsumptionWhPerDistance,
    ];

    /// The column name, which the SQL's ORDER BY compares against. Nothing
    /// checks at compile time that the SQL spells it the same way;
    /// `src/db/tests/drives.rs` sorts by every key.
    const fn as_str(self) -> &'static str {
        match self {
            Self::StartDate => "start_date",
            Self::StartAddress => "start_address",
            Self::EndAddress => "end_address",
            Self::DurationMin => "duration_min",
            Self::Distance => "distance",
            Self::StartBatteryLevel => "start_battery_level",
            Self::EndBatteryLevel => "end_battery_level",
            Self::OutsideTemp => "outside_temp",
            Self::SpeedAvg => "speed_avg",
            Self::SpeedMax => "speed_max",
            Self::PowerMax => "power_max",
            Self::HasReducedRange => "has_reduced_range",
            Self::Efficiency => "efficiency",
            Self::ConsumptionKwh => "consumption_kwh",
            Self::ConsumptionWhPerDistance => "consumption_wh_per_distance",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Direction {
    Ascending,
    Descending,
}

impl Direction {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Ascending => "asc",
            Self::Descending => "desc",
        }
    }
}

/// Sort by `key` in `direction`, NULLs last either way, then by drive id,
/// newest first.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sort {
    pub key: SortKey,
    pub direction: Direction,
}

/// The dashboard's variables, plus the sort.
#[derive(Clone, Debug)]
pub struct Params {
    /// `$car_id`
    pub car_id: i16,
    /// `$__timeFilter(start_date)`: drives that started between `from` and
    /// `to`, both included.
    pub from: Timestamp,
    pub to: Timestamp,
    /// `$length_unit`
    pub length_unit: LengthUnit,
    /// `$temp_unit`
    pub temperature_unit: TemperatureUnit,
    /// `${preferred_range}`
    pub preferred_range: PreferredRange,
    /// `$min_dist`, in `length_unit`. Always applied, as in the dashboard,
    /// so drives without a distance never show up.
    pub min_distance: BigDecimal,
    /// `$min_speed`, average speed in `length_unit` per hour. Always applied.
    pub min_speed: BigDecimal,
    /// `$geofence`
    pub geofences: Geofences,
    /// `$location`: drives whose start or end address contains this text,
    /// ignoring case; `%` and `_` match any text or character. `None` for
    /// no filter, which is what the dashboard's empty box does.
    pub location: Option<String>,
    /// `$efficiency`
    pub efficiency: Efficiency,
    /// `None`: newest drive first, the dashboard's order.
    pub sort: Option<Sort>,
}

/// One row of the dashboard table: a drive.
///
/// Columns and Postgres types are the dashboard's; NUMERIC decodes to
/// `BigDecimal`. Distances and speeds are in [`Params::length_unit`],
/// temperatures in [`Params::temperature_unit`]; the dashboard puts the
/// unit into the column names instead (`distance_km`, ...). sqlx infers
/// every column but `car_id`, `drive_id` and `start_date` as nullable, see
/// `vampire_drain::Row`.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    pub start_date_ts: Option<BigDecimal>,
    pub end_date_ts: Option<BigDecimal>,
    pub car_id: i16,
    /// Link target into the web UI: the geofence, or a new one there.
    pub start_path: Option<String>,
    pub end_path: Option<String>,
    /// `HH24:MI`
    pub duration_str: Option<String>,
    pub drive_id: i32,
    pub start_date: Timestamp,
    pub start_address: Option<String>,
    pub end_address: Option<String>,
    pub duration_min: Option<i16>,
    pub distance: Option<BigDecimal>,
    /// The dashboard's `% Start`.
    pub start_battery_level: Option<i16>,
    /// The dashboard's `% End`.
    pub end_battery_level: Option<i16>,
    pub outside_temp: Option<BigDecimal>,
    pub speed_avg: Option<BigDecimal>,
    pub speed_max: Option<BigDecimal>,
    /// kW
    pub power_max: Option<i16>,
    /// More than a quarter of the drive's positions had a battery level
    /// above the usable level; NULL without positions with a range.
    pub has_reduced_range: Option<bool>,
    pub efficiency: Option<f64>,
    /// The dashboard's `consumption_kWh`.
    pub consumption_kwh: Option<f64>,
    /// Wh per `length_unit`, the dashboard's `consumption_kWh_km` / `_mi`.
    pub consumption_wh_per_distance: Option<f64>,
}

/// The drives matching `params`, in the order of [`Params::sort`].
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
    let geofences = match &params.geofences {
        Geofences::All => None,
        Geofences::Any(ids) => Some(ids.as_slice()),
    };
    sqlx::query_file!(
        "src/db/drives.sql",
        params.car_id,
        types::to_column(params.from),
        types::to_column(params.to),
        // sqlx has no built-in mapping for the Postgres enums; `as` names
        // the Rust type to encode them with. Only the Rust type is checked
        // at compile time, not that it matches the Postgres enum.
        types::LengthUnit::from(params.length_unit) as types::LengthUnit,
        types::TemperatureUnit::from(params.temperature_unit) as types::TemperatureUnit,
        types::PreferredRange::from(params.preferred_range) as types::PreferredRange,
        params.min_distance,
        params.min_speed,
        geofences,
        params.location,
        params.efficiency.as_str(),
        params.sort.map(|sort| sort.key.as_str()),
        params.sort.map(|sort| sort.direction.as_str()),
    )
    .fetch_all(executor)
    .await?
    .into_iter()
    .map(|row| {
        Ok(Row {
            start_date_ts: row.start_date_ts,
            end_date_ts: row.end_date_ts,
            car_id: row.car_id,
            start_path: row.start_path,
            end_path: row.end_path,
            duration_str: row.duration_str,
            drive_id: row.drive_id,
            start_date: types::from_column(row.start_date)?,
            start_address: row.start_address,
            end_address: row.end_address,
            duration_min: row.duration_min,
            distance: row.distance,
            start_battery_level: row.start_battery_level,
            end_battery_level: row.end_battery_level,
            outside_temp: row.outside_temp,
            speed_avg: row.speed_avg,
            speed_max: row.speed_max,
            power_max: row.power_max,
            has_reduced_range: row.has_reduced_range,
            efficiency: row.efficiency,
            consumption_kwh: row.consumption_kwh,
            consumption_wh_per_distance: row.consumption_wh_per_distance,
        })
    })
    .collect()
}
