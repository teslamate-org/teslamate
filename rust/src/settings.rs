//! Values of the `settings` table that queries take as parameters. The
//! database layer maps each to the Postgres enum of the same name.

/// Which of the car's range estimates to use, the `preferred_range`
/// setting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PreferredRange {
    Ideal,
    Rated,
}

/// Unit of distances and ranges, the `unit_of_length` setting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LengthUnit {
    Km,
    Mi,
}

/// Unit of temperatures, the `unit_of_temperature` setting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TemperatureUnit {
    Celsius,
    Fahrenheit,
}
