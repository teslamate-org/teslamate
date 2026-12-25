//! Compares `db::vampire_drain` with the SQL of the Grafana dashboard it
//! ports, read from `grafana/dashboards/vampire-drain.json` at run time, so
//! a change to either side shows up here. See `database` for what it needs;
//! run it with
//!
//! ```sh
//! cargo test db::tests::vampire_drain -- --ignored
//! ```

use std::cmp::Reverse;

use jiff::Timestamp;
use sqlx::{AssertSqlSafe, Postgres, Row as _, Transaction, postgres::PgRow};

use super::common::{
    self, Result, column_names, dashboard_sql, expand, length_unit, preferred_range, utc,
};
use crate::{
    db::{
        BigDecimal, types,
        vampire_drain::{self, Params, Row},
    },
    settings::{LengthUnit, PreferredRange},
};

/// The car all fixtures belong to.
const CAR_ID: i16 = -1;

const FIXTURES: &str = include_str!("fixtures/vampire_drain.sql");

// The starts of the parked periods in the fixtures, by their names there.
const G1: &str = "2024-03-01T09:00:00Z";
const G2: &str = "2024-03-01T23:00:00Z";
const G5: &str = "2024-03-03T10:00:00Z";
const G6: &str = "2024-03-04T10:45:00Z";
const G7: &str = "2024-03-05T12:00:00Z";

#[tokio::test]
#[ignore = "needs a Postgres database, see src/db/tests/database.rs; fails without one"]
async fn port_returns_the_rows_of_the_dashboard_query() -> Result<()> {
    let sql = dashboard_sql("vampire-drain.json", "Vampire Drain")?;
    let mut transaction = common::transaction_with(FIXTURES).await?;
    let base = base()?;

    for preferred_range in [PreferredRange::Ideal, PreferredRange::Rated] {
        for length_unit in [LengthUnit::Km, LengthUnit::Mi] {
            let params = Params {
                preferred_range,
                length_unit,
                ..base
            };
            let rows = compare(&mut transaction, &sql, &params).await?;
            assert_eq!(starts(&rows), times(&[G6, G5, G1])?, "{params:?}");
            assert!(
                rows.iter().any(|row| row.has_reduced_range == Some(1))
                    && rows.iter().any(|row| row.has_reduced_range == Some(0)),
                "{params:?}: the fixtures no longer cover both has_reduced_range values",
            );
            assert!(
                rows.iter().any(|row| row
                    .standby
                    .as_ref()
                    .is_some_and(|s| s > &BigDecimal::from(0))),
                "{params:?}: the fixtures no longer cover standby",
            );
        }
    }

    let filtered = [
        // The minimum is exclusive: G2 is parked for 2 h, G7 for 6 h, G5 and
        // G6 for 24 h.
        (1, base.from, base.to, vec![G7, G6, G5, G2, G1]),
        (2, base.from, base.to, vec![G7, G6, G5, G1]),
        (5, base.from, base.to, vec![G7, G6, G5, G1]),
        (23, base.from, base.to, vec![G6, G5]),
        // A period needs the entries at both of its ends in the time range.
        (6, utc("2024-03-01T08:00:01Z")?, base.to, vec![G6, G5]),
        (6, base.from, utc("2024-03-05T10:44:59Z")?, vec![G5, G1]),
    ];
    for (min_duration_hours, from, to, expected) in filtered {
        let params = Params {
            from,
            to,
            min_duration_hours,
            ..base
        };
        let rows = compare(&mut transaction, &sql, &params).await?;
        assert_eq!(starts(&rows), times(&expected)?, "{params:?}");
    }

    transaction.rollback().await?;
    Ok(())
}

/// The time range of the fixtures, from the first to the last entry in it.
fn base() -> Result<Params> {
    Ok(Params {
        car_id: CAR_ID,
        from: utc("2024-03-01T08:00:00Z")?,
        to: utc("2024-03-05T18:00:00Z")?,
        min_duration_hours: 6,
        preferred_range: PreferredRange::Rated,
        length_unit: LengthUnit::Km,
    })
}

/// Runs the dashboard SQL and the port for `params`, checks that they return
/// the same rows, and returns them.
async fn compare(
    transaction: &mut Transaction<'static, Postgres>,
    sql: &str,
    params: &Params,
) -> Result<Vec<Row>> {
    let reference = expand_for(sql, params)?;
    let rows = sqlx::query(AssertSqlSafe(reference))
        .fetch_all(&mut **transaction)
        .await?;
    assert!(!rows.is_empty(), "{params:?}: no rows, nothing to compare");
    assert_eq!(
        column_names(rows.first()),
        expected_column_names(params.length_unit),
        "{params:?}: the dashboard's columns changed",
    );
    let mut expected = rows.iter().map(decode).collect::<Result<Vec<_>>>()?;
    // The dashboard leaves the order to its CTE; the port orders newest
    // first. The fixtures have no two equal start dates.
    expected.sort_by_key(|row| Reverse(row.start_date));

    let actual = vampire_drain::fetch_on(&mut **transaction, params).await?;
    assert_eq!(actual, expected, "{params:?}: port and dashboard differ");
    Ok(actual)
}

fn starts(rows: &[Row]) -> Vec<Option<Timestamp>> {
    rows.iter().map(|row| row.start_date).collect()
}

fn times(rfc3339: &[&str]) -> Result<Vec<Option<Timestamp>>> {
    rfc3339.iter().map(|time| utc(time).map(Some)).collect()
}

/// The dashboard SQL for `params`. No casts or other changes are needed
/// for the result to decode into [`Row`].
fn expand_for(sql: &str, params: &Params) -> Result<String> {
    expand(
        sql,
        params.from,
        params.to,
        &[
            ("$car_id", &params.car_id.to_string()),
            ("$duration", &params.min_duration_hours.to_string()),
            (
                "${preferred_range}",
                preferred_range(params.preferred_range),
            ),
            ("$length_unit", length_unit(params.length_unit)),
            ("${length_unit}", length_unit(params.length_unit)),
        ],
    )
}

fn expected_column_names(length_unit: LengthUnit) -> Vec<String> {
    let unit = common::length_unit(length_unit);
    [
        "start_date_ts",
        "end_date_ts",
        "start_date",
        "end_date",
        "duration",
        "standby",
        "soc_diff",
        "has_reduced_range",
        &format!("range_diff_{unit}"),
        "consumption",
        "avg_power",
        &format!("range_lost_per_hour_{unit}"),
    ]
    .map(str::to_owned)
    .to_vec()
}

/// A dashboard row as a [`Row`], by column position; `column_names`
/// checks the positions.
fn decode(row: &PgRow) -> Result<Row> {
    Ok(Row {
        start_date_ts: row.try_get(0)?,
        end_date_ts: row.try_get(1)?,
        start_date: types::from_nullable_column(row.try_get(2)?)?,
        end_date: types::from_nullable_column(row.try_get(3)?)?,
        duration: row.try_get(4)?,
        standby: row.try_get(5)?,
        soc_diff: row.try_get(6)?,
        has_reduced_range: row.try_get(7)?,
        range_diff: row.try_get(8)?,
        consumption: row.try_get(9)?,
        avg_power: row.try_get(10)?,
        range_lost_per_hour: row.try_get(11)?,
    })
}
