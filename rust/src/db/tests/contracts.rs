//! Checks the ports against the contracts in
//! `elixir/test/fixtures/contracts`, read at run time: language-neutral cases
//! of what an operation does, which the Elixir code is checked against, too.
//! `elixir/test/support/contract.ex` describes their format, and
//! `elixir/test/support/contract/database.ex` that of the database in them.
//!
//! A contract is replayed here once its operation is ported. Add a test for
//! it, which calls [`replay`], and its name to [`PORTED`].
//!
//! See `database` for what the tests need; run them with
//!
//! ```sh
//! cargo test db::tests::contracts -- --ignored --nocapture
//! ```
//!
//! `--nocapture` lists the contracts that are not ported yet.
//!
//! A port that differs from the contract, which the Elixir code meets, is
//! pinned in [`PINS`] with its issue.

use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
};

use serde_json::{Map, Value, json};
use sqlx::{AssertSqlSafe, PgConnection, Postgres, Row as _, Transaction};

use super::database::{self, Result};
use crate::db::close_drive::{self, Outcome};

/// The contracts replayed below.
const PORTED: [&str; 1] = ["drive_closing"];

/// Cases a port does not meet: contract, case, issue and how the port's
/// outcome differs from `expect`, as a JSON merge patch (RFC 7386). The fix
/// removes the entry.
const PINS: [(&str, &str, &str, &str); 2] = [
    (
        "drive_closing",
        "a drive whose positions lack the terrain elevation is queued for it",
        "#6149",
        r#"{"database": {"terrain_elevation_queue": null}}"#,
    ),
    (
        "drive_closing",
        "a poll that a late stream position shows to lie in no stream gap loses its terrain elevation",
        "#6149",
        r#"{"database": {
            "drives": {"updated": {"drives_1": {"ascent": 30}}},
            "positions": null
        }}"#,
    ),
];

/// The tables of the cases, in the order of their foreign keys, with the
/// column that identifies a row.
const TABLES: [(&str, &str); 6] = [
    ("car_settings", "id"),
    ("cars", "id"),
    ("geofences", "id"),
    ("drives", "id"),
    ("positions", "id"),
    ("terrain_elevation_queue", "drive_id"),
];

/// The columns of a drive that refer to positions, which refer to the drive:
/// set once both are inserted.
const DRIVE_POSITIONS: [&str; 2] = ["start_position_id", "end_position_id"];

/// Set by the application, and left out of the contracts.
const TIMESTAMPS: [&str; 2] = ["inserted_at", "updated_at"];

/// `<table>_<n>` stands for the id `ID_BASE + n`, as in
/// `elixir/test/support/contract/database.ex`.
const ID_BASE: i64 = -30_000;

#[tokio::test]
#[ignore = "needs a Postgres database, see src/db/tests/database.rs; fails without one"]
async fn port_closes_drives_like_the_contract() -> Result<()> {
    let mut transaction = database::transaction().await?;
    let mut failures = Vec::new();

    for case in pinned("drive_closing", cases("drive_closing")?)? {
        let mut savepoint = sqlx::Acquire::begin(&mut *transaction).await?;
        let before = start(&mut savepoint, &case).await?;

        let drive_id = i32::try_from(id(&case.given["drive"])?)?;
        let result = match close_drive::close_drive_on(&mut *savepoint, drive_id).await? {
            Outcome::Closed(_) => "closed",
            Outcome::Deleted => "deleted",
        };

        failures.extend(check(&mut savepoint, &case, &before, &json!(result)).await?);
        savepoint.rollback().await?;
    }

    transaction.rollback().await?;
    assert!(failures.is_empty(), "\n{}", failures.join("\n\n"));
    Ok(())
}

/// Reads files outside `rust/`, which the package build does not have, so it
/// is ignored like the tests that need a database.
#[test]
#[ignore = "reads the contracts in elixir/, which the package build does not have"]
fn every_ported_contract_exists() -> Result<()> {
    let mut names = Vec::new();
    for entry in fs::read_dir(directory())? {
        let path = entry?.path();
        names.extend(
            path.file_stem()
                .map(|stem| stem.to_string_lossy().into_owned()),
        );
    }
    names.sort();

    for ported in PORTED {
        assert!(
            names.iter().any(|name| name == ported),
            "no contract {ported}"
        );
    }
    names.retain(|name| !PORTED.contains(&name.as_str()));
    println!("not ported yet: {}", names.join(", "));
    Ok(())
}

/// The cases with the outcomes in [`PINS`].
fn pinned(contract: &str, mut cases: Vec<Case>) -> Result<Vec<Case>> {
    for (_, name, issue, patch) in PINS.iter().filter(|(of, ..)| *of == contract) {
        let case = cases
            .iter_mut()
            .find(|case| case.name == *name)
            .ok_or_else(|| format!("PINS lists \"{name}\", which {contract} does not have"))?;
        case.name = format!("{name} (pins {issue}; if this is the fix, remove it from PINS)");
        merge(&mut case.expect, &serde_json::from_str(patch)?);
    }
    Ok(cases)
}

/// Applies a JSON merge patch: null removes a key, an object is merged, and
/// any other value replaces the one there.
fn merge(target: &mut Value, patch: &Value) {
    let (Value::Object(target), Value::Object(patch)) = (&mut *target, patch) else {
        *target = patch.clone();
        return;
    };
    for (key, value) in patch {
        if value.is_null() {
            target.remove(key);
        } else {
            merge(target.entry(key.clone()).or_insert(Value::Null), value);
        }
    }
}

struct Case {
    name: String,
    /// What the operation gets, without `database`.
    given: Map<String, Value>,
    /// The rows by table, the contract's `common` ones first.
    database: BTreeMap<String, Vec<Map<String, Value>>>,
    expect: Value,
}

fn directory() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../elixir/test/fixtures/contracts")
}

fn cases(contract: &str) -> Result<Vec<Case>> {
    let path = directory().join(format!("{contract}.json"));
    let text = fs::read_to_string(&path).map_err(|e| format!("{}: {e}", path.display()))?;
    let contract: Value = serde_json::from_str(&text)?;
    let common = &contract["common"]["database"];

    let cases = contract["cases"].as_array().ok_or("no cases")?;
    cases
        .iter()
        .map(|case| {
            let mut given = case["given"].as_object().cloned().ok_or("no given")?;
            let mut database = BTreeMap::new();
            for tables in [Some(common.clone()), given.remove("database")] {
                add_rows(&mut database, tables.as_ref())?;
            }
            Ok(Case {
                name: case["name"].as_str().ok_or("no name")?.to_owned(),
                given,
                database,
                expect: case["expect"].clone(),
            })
        })
        .collect()
}

fn add_rows(
    database: &mut BTreeMap<String, Vec<Map<String, Value>>>,
    tables: Option<&Value>,
) -> Result<()> {
    for (table, rows) in tables.and_then(Value::as_object).into_iter().flatten() {
        if !TABLES.iter().any(|(known, _)| known == table) {
            return Err(format!("add the table {table} to TABLES").into());
        }
        for row in rows.as_array().into_iter().flatten() {
            let row = row.as_object().cloned().ok_or("a row that is no object")?;
            database.entry(table.clone()).or_default().push(row);
        }
    }
    Ok(())
}

/// The rows of a case by table and id.
type Snapshot = BTreeMap<&'static str, BTreeMap<i64, Map<String, Value>>>;

/// Inserts the rows of the case and returns them as the database holds them.
async fn start(transaction: &mut Transaction<'_, Postgres>, case: &Case) -> Result<Snapshot> {
    for (table, _) in TABLES {
        for row in case.database.get(table).into_iter().flatten() {
            let mut row = row.clone();
            if table == "drives" {
                row.retain(|column, _| !DRIVE_POSITIONS.contains(&column.as_str()));
            }
            insert(&mut *transaction, table, row)
                .await
                .map_err(|e| format!("{}: cannot insert into {table}: {e}", case.name))?;
        }
    }
    for drive in case.database.get("drives").into_iter().flatten() {
        for column in DRIVE_POSITIONS {
            if let Some(position) = drive.get(column) {
                let (position, drive) = (id(position)?, id(&drive["id"])?);
                let sql = format!("UPDATE drives SET {column} = $1::bigint WHERE id = $2::bigint");
                sqlx::query(AssertSqlSafe(sql))
                    .bind(position)
                    .bind(drive)
                    .execute(&mut **transaction)
                    .await?;
            }
        }
    }
    snapshot(&mut *transaction).await
}

/// Inserts the given columns only, so that the others get their defaults.
/// Postgres converts the values to the column types.
async fn insert(
    connection: &mut PgConnection,
    table: &str,
    mut row: Map<String, Value>,
) -> Result<()> {
    if table == "cars" || table == "geofences" {
        for column in TIMESTAMPS {
            row.insert(column.to_owned(), json!("2000-01-01T00:00:00"));
        }
    }
    for (column, value) in &mut row {
        if references(table, column).is_some() && !value.is_null() {
            *value = json!(id(value)?);
        }
    }
    let columns = row.keys().cloned().collect::<Vec<_>>().join(", ");
    let sql = format!(
        "INSERT INTO {table} ({columns}) \
         SELECT {columns} FROM jsonb_populate_record(NULL::{table}, $1::text::jsonb)"
    );
    sqlx::query(AssertSqlSafe(sql))
        .bind(Value::Object(row).to_string())
        .execute(connection)
        .await?;
    Ok(())
}

/// The rows with a negative id, which are the case's. An operation that
/// inserts a row with an id of its own needs more than that.
async fn snapshot(connection: &mut PgConnection) -> Result<Snapshot> {
    let mut snapshot = Snapshot::new();
    for (table, key) in TABLES {
        let sql = format!("SELECT to_jsonb(t)::text FROM {table} t WHERE {key} < 0");
        let mut rows = BTreeMap::new();
        for row in sqlx::query(AssertSqlSafe(sql))
            .fetch_all(&mut *connection)
            .await?
        {
            let mut row: Map<String, Value> = serde_json::from_str(row.try_get(0)?)?;
            row.retain(|column, _| !TIMESTAMPS.contains(&column.as_str()));
            let id = row[key].as_i64().ok_or("a row without an id")?;
            rows.insert(id, row);
        }
        snapshot.insert(table, rows);
    }
    Ok(snapshot)
}

/// How the outcome of the case differs from what it expects, if it does.
async fn check(
    transaction: &mut Transaction<'_, Postgres>,
    case: &Case,
    before: &Snapshot,
    result: &Value,
) -> Result<Option<String>> {
    let now = snapshot(&mut *transaction).await?;
    let actual = json!({"result": result, "database": changes(before, &now)});
    Ok((!same(&actual, &case.expect)).then(|| {
        format!(
            "{}\nexpected: {:#}\nactual: {actual:#}",
            case.name, case.expect
        )
    }))
}

/// What changed, in the form of a contract's `expect`.
fn changes(before: &Snapshot, now: &Snapshot) -> Value {
    let mut tables = Map::new();
    for (table, key) in TABLES {
        let (old, new) = (&before[table], &now[table]);
        // The entry of the queue is named by its drive.
        let named = references(table, key).unwrap_or(table);

        let inserted: Vec<Value> = new
            .iter()
            .filter(|(id, _)| !old.contains_key(id))
            .map(|(_, row)| {
                let columns = row.iter().filter(|(_, value)| !value.is_null());
                Value::Object(labelled(table, columns))
            })
            .collect();
        let updated: Map<String, Value> = new
            .iter()
            .filter_map(|(id, row)| {
                let old = old.get(id)?;
                let columns = row
                    .iter()
                    .filter(|(column, value)| old.get(*column) != Some(value));
                let changed = labelled(table, columns);
                (!changed.is_empty()).then(|| (label(named, *id), Value::Object(changed)))
            })
            .collect();
        let deleted: Vec<String> = old
            .keys()
            .filter(|id| !new.contains_key(id))
            .map(|id| label(named, *id))
            .collect();

        let mut change = Map::new();
        if !inserted.is_empty() {
            change.insert("inserted".to_owned(), json!(inserted));
        }
        if !updated.is_empty() {
            change.insert("updated".to_owned(), Value::Object(updated));
        }
        if !deleted.is_empty() {
            change.insert("deleted".to_owned(), json!(deleted));
        }
        if !change.is_empty() {
            tables.insert(table.to_owned(), Value::Object(change));
        }
    }
    Value::Object(tables)
}

/// The columns with the ids in them replaced by labels.
fn labelled<'a>(
    table: &str,
    columns: impl Iterator<Item = (&'a String, &'a Value)>,
) -> Map<String, Value> {
    columns
        .map(|(column, value)| {
            let label = references(table, column)
                .and_then(|referenced| Some(json!(label(referenced, value.as_i64()?))));
            (column.clone(), label.unwrap_or_else(|| value.clone()))
        })
        .collect()
}

/// The table whose ids the column holds.
fn references<'a>(table: &'a str, column: &str) -> Option<&'a str> {
    match column {
        "id" => Some(table),
        "settings_id" => Some("car_settings"),
        "car_id" => Some("cars"),
        "drive_id" => Some("drives"),
        "start_position_id" | "end_position_id" => Some("positions"),
        "start_geofence_id" | "end_geofence_id" => Some("geofences"),
        _ => None,
    }
}

fn label(table: &str, id: i64) -> String {
    format!("{table}_{}", id - ID_BASE)
}

/// The id a label stands for.
fn id(label: &Value) -> Result<i64> {
    label
        .as_str()
        .and_then(|label| label.rsplit_once('_'))
        .and_then(|(_, n)| n.parse::<i64>().ok())
        .map(|n| ID_BASE + n)
        .ok_or_else(|| format!("not an id label: {label}").into())
}

/// Equality of JSON values in which 11 and 11.0 are the same number:
/// `serde_json` tells them apart, JSON does not.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(a), Value::Number(b)) => a.as_f64() == b.as_f64(),
        (Value::Array(a), Value::Array(b)) => {
            a.len() == b.len() && a.iter().zip(b).all(|(a, b)| same(a, b))
        }
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len()
                && a.iter()
                    .all(|(key, a)| b.get(key).is_some_and(|b| same(a, b)))
        }
        _ => a == b,
    }
}
