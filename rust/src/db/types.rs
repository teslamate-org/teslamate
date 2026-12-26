//! How values cross the boundary to the driver: the Postgres enums of the
//! `settings` table, and `timestamp` columns.

use jiff::{Timestamp, tz::Offset};
use jiff_sqlx::{DateTime, ToSqlx as _};

use crate::settings;

/// The Postgres enum `preferred_range`.
#[derive(Clone, Copy, sqlx::Type)]
#[sqlx(type_name = "preferred_range", rename_all = "lowercase")]
pub(super) enum PreferredRange {
    Ideal,
    Rated,
}

impl From<settings::PreferredRange> for PreferredRange {
    fn from(range: settings::PreferredRange) -> Self {
        match range {
            settings::PreferredRange::Ideal => Self::Ideal,
            settings::PreferredRange::Rated => Self::Rated,
        }
    }
}

/// The Postgres enum `unit_of_length`.
#[derive(Clone, Copy, sqlx::Type)]
#[sqlx(type_name = "unit_of_length", rename_all = "lowercase")]
pub(super) enum LengthUnit {
    Km,
    Mi,
}

impl From<settings::LengthUnit> for LengthUnit {
    fn from(unit: settings::LengthUnit) -> Self {
        match unit {
            settings::LengthUnit::Km => Self::Km,
            settings::LengthUnit::Mi => Self::Mi,
        }
    }
}

/// The Postgres enum `unit_of_temperature`.
#[derive(Clone, Copy, sqlx::Type)]
#[sqlx(type_name = "unit_of_temperature")]
pub(super) enum TemperatureUnit {
    #[sqlx(rename = "C")]
    Celsius,
    #[sqlx(rename = "F")]
    Fahrenheit,
}

impl From<settings::TemperatureUnit> for TemperatureUnit {
    fn from(unit: settings::TemperatureUnit) -> Self {
        match unit {
            settings::TemperatureUnit::Celsius => Self::Celsius,
            settings::TemperatureUnit::Fahrenheit => Self::Fahrenheit,
        }
    }
}

/// `timestamp` as the value of a `timestamp` column (without time zone);
/// these columns hold UTC.
pub(super) fn to_column(timestamp: Timestamp) -> DateTime {
    Offset::UTC.to_datetime(timestamp).to_sqlx()
}

/// The point in time a `timestamp` column holds, read as UTC.
///
/// # Errors
///
/// Fails if the value is outside the range of [`Timestamp`].
pub(super) fn from_column(column: DateTime) -> Result<Timestamp, jiff::Error> {
    Offset::UTC.to_timestamp(column.to_jiff())
}

/// [`from_column`] for a column that can be NULL.
///
/// # Errors
///
/// Fails if the value is outside the range of [`Timestamp`].
pub(super) fn from_nullable_column(
    column: Option<DateTime>,
) -> Result<Option<Timestamp>, jiff::Error> {
    column.map(from_column).transpose()
}

#[cfg(test)]
mod tests {
    use jiff::{Timestamp, civil};

    use super::{from_column, from_nullable_column, to_column};

    #[test]
    fn reads_and_writes_timestamp_columns_as_utc() -> Result<(), jiff::Error> {
        let timestamp: Timestamp = "2024-05-01T12:30:00Z".parse()?;

        let column = to_column(timestamp);
        assert_eq!(column.to_jiff(), civil::date(2024, 5, 1).at(12, 30, 0, 0));
        assert_eq!(from_column(column)?, timestamp);
        assert_eq!(from_nullable_column(Some(column))?, Some(timestamp));
        assert_eq!(from_nullable_column(None)?, None);
        Ok(())
    }

    // Ecto writes `utc_datetime_usec`, and a date before 1970 has a negative
    // number of microseconds since the epoch.
    #[test]
    fn keeps_microseconds_on_both_sides_of_the_epoch() -> Result<(), jiff::Error> {
        for time in ["2024-05-01T12:30:00.123456Z", "1969-12-31T23:59:59.999999Z"] {
            let timestamp: Timestamp = time.parse()?;
            assert_eq!(from_column(to_column(timestamp))?, timestamp, "{time}");
        }
        Ok(())
    }
}
