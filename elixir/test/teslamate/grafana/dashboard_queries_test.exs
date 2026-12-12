defmodule TeslaMate.Grafana.DashboardQueriesTest do
  @moduledoc """
  Guards for the contracts between what TeslaMate writes to the database and
  how the Grafana dashboard queries read it: how rows are recorded, which
  column types they use, which indexes the queries rely on, and the
  calculations that dashboards repeat from TeslaMate.

  A broken contract raises no error. The dashboard keeps rendering and shows
  wrong numbers, so the suite has to catch it when either side changes.

  The guards read the dashboard JSON as text. They do not run the queries and
  cannot see what Grafana substitutes for its variables and macros. Each
  guard comes with detector tests that show it flags the broken form and
  accepts the correct ones.

  A test belongs here only when it pins such a contract. Tests of Grafana
  variable templating, panel layout or other dashboard design do not: design
  is not a contract with the data TeslaMate writes. Neither do tests that run
  a dashboard query with hand-substituted variables: they check hand-written
  SQL instead of what Grafana runs, and pass while the dashboard is broken.
  """

  use ExUnit.Case, async: true

  @dashboard_directory Path.expand("../../../../grafana/dashboards", __DIR__)
  @query_keys ~w(definition query rawSql)

  # A latest-position lookup needs the partial-index predicate introduced in
  # #5438. Match each positions block independently so a filter in another CTE
  # cannot hide an unindexed lookup.
  @latest_position_block ~r/from positions\b(?:(?!\bfrom\b).)*?order by date desc(?:(?!\bfrom\b).)*?limit 1\b/

  # The energy integration falls back to charger_power when phase detection
  # fails (#5558). Power expressions built on a detected phase count (the
  # former determine_phases variable or a per-row phases column) replicate
  # that integration and must carry the same fallback.
  @phases_power_without_fallback ~r/(?<!coalesce\()(?<![\w.])(?:cast\(nullif\(\$\{determine_phases:sqlstring\}, ''\) as numeric\)|(?:\w+\.)?phases) \* (?:\w+\.)?charger_actual_current/

  # charger_actual_current and charger_voltage are smallint columns and
  # Postgres multiplies two smallints into a smallint — battery-side DC
  # readings (e.g. 155 A x 230 V) overflow the product. A chain that already
  # starts with a wider type is safe.
  @uncast_smallint_product ~r/(?<!\* )(?:\w+\.)?charger_actual_current \* (?:\w+\.)?charger_voltage/

  # TeslaMate stores the position that ends a drive once, with the drive's
  # drive_id, so the last position of one drive can be followed directly by
  # the first position of the next drive. A window over positions therefore
  # compares the neighbour's drive_id with the row's to tell whether both
  # belong to the same drive; a test for null counts the step between two
  # drives as driving.
  @drive_id_window ~r/
    (?(DEFINE)
      (?<window_spec> \( (?: [^()]++ | (?&window_spec) )*+ \) )
      (?<comparison> \ ?(?:=|<>|!=)\ ? | \ is\ (?:not\ )?distinct\ from\ )
      (?<column> \b(?:\w+\.)?drive_id\b )
    )
    (?<compared_before> (?&column) (?&comparison) )?
    (?<window> \b(?:lead|lag)\ ?\(\ ?(?:\w+\.)?drive_id\b[^()]*\)\ over\ (?:\w++|(?&window_spec)) )
    (?<compared_after> (?&comparison) (?&column) )?
  /x

  test "latest position queries use complete position rows" do
    queries = dashboard_directory_queries()

    assert queries != []

    offenders =
      queries
      |> Enum.flat_map(fn {path, query} ->
        query
        |> unfiltered_latest_position_blocks()
        |> Enum.map(&"#{path}: #{&1}")
      end)

    assert offenders == []
  end

  test "detector flags a positions block missing the filter even when it appears elsewhere" do
    query = """
    WITH metadata AS (SELECT 1 WHERE ideal_battery_range_km IS NOT NULL)
    SELECT date FROM positions WHERE car_id = 1 ORDER BY date DESC LIMIT 1
    """

    assert unfiltered_latest_position_blocks(query) != []
  end

  test "detector accepts a positions block with the filter" do
    query =
      "SELECT date FROM positions WHERE car_id = 1 AND ideal_battery_range_km IS NOT NULL " <>
        "ORDER BY date DESC LIMIT 1"

    assert unfiltered_latest_position_blocks(query) == []
  end

  test "detector handles EXTRACT expressions in a positions block" do
    query = """
    SELECT EXTRACT(EPOCH FROM date)
    FROM positions
    WHERE car_id = 1
    ORDER BY date DESC
    LIMIT 1
    """

    assert unfiltered_latest_position_blocks(query) != []
  end

  test "detector ignores positions queries with a larger limit" do
    query = "SELECT date FROM positions WHERE car_id = 1 ORDER BY date DESC LIMIT 10"

    assert unfiltered_latest_position_blocks(query) == []
  end

  test "phases-based power expressions fall back to charger_power" do
    offenders =
      dashboard_directory_queries()
      |> Enum.filter(fn {_path, query} -> normalize(query) =~ @phases_power_without_fallback end)
      |> Enum.map(fn {path, _query} -> path end)

    assert offenders == []
  end

  test "detector flags a phases power expression without the fallback" do
    unfixed =
      "avg(case when charger_phases >= 1 then " <>
        "cast(nullif(${determine_phases:sqlstring}, '') as numeric) * charger_actual_current" <>
        " * charger_voltage / 1000.0 else charger_power end)"

    assert normalize(unfixed) =~ @phases_power_without_fallback

    fixed =
      "avg(case when charger_phases >= 1 then " <>
        "coalesce(cast(nullif(${determine_phases:sqlstring}, '') as numeric) * charger_actual_current" <>
        " * charger_voltage / 1000.0, charger_power) else charger_power end)"

    refute normalize(fixed) =~ @phases_power_without_fallback

    per_row_unfixed =
      "avg(case when c.charger_phases >= 1 then " <>
        "ph.phases * charger_actual_current * charger_voltage / 1000.0 else c.charger_power end)"

    assert normalize(per_row_unfixed) =~ @phases_power_without_fallback

    per_row_fixed =
      "avg(case when c.charger_phases >= 1 then " <>
        "coalesce(ph.phases * charger_actual_current * charger_voltage / 1000.0, c.charger_power) " <>
        "else c.charger_power end)"

    refute normalize(per_row_fixed) =~ @phases_power_without_fallback
  end

  test "phase detection queries never yield a phase count of zero" do
    tolerance_queries =
      dashboard_directory_queries()
      |> Enum.map(fn {path, query} -> {path, normalize(query)} end)
      |> Enum.filter(fn {_path, query} -> String.contains?(query, "abs(round(p) - p) <= 0.3") end)

    assert tolerance_queries != []

    offenders =
      tolerance_queries
      |> Enum.reject(fn {_path, query} ->
        String.contains?(query, "round(p) > 0 and abs(round(p) - p) <= 0.3")
      end)
      |> Enum.map(fn {path, _query} -> path end)

    assert offenders == []
  end

  test "smallint products in queries are cast before multiplying" do
    offenders =
      dashboard_directory_queries()
      |> Enum.filter(fn {_path, query} -> normalize(query) =~ @uncast_smallint_product end)
      |> Enum.map(fn {path, _query} -> path end)

    assert offenders == []
  end

  test "detector flags an uncast smallint product" do
    uncast = "nullif(c.charger_actual_current * c.charger_voltage, 0)"
    assert normalize(uncast) =~ @uncast_smallint_product

    cast = "nullif(c.charger_actual_current::int * c.charger_voltage, 0)"
    refute normalize(cast) =~ @uncast_smallint_product

    numeric_chain = "cast(x as numeric) * charger_actual_current * charger_voltage / 1000.0"
    refute normalize(numeric_chain) =~ @uncast_smallint_product
  end

  test "drive_id windows compare the neighbour's drive_id with the row's" do
    offenders =
      dashboard_directory_queries()
      |> Enum.flat_map(fn {path, query} ->
        query
        |> uncompared_drive_id_windows()
        |> Enum.map(&"#{path}: #{&1}")
      end)

    assert offenders == []
  end

  test "detector flags a drive_id window that is not compared with the row's drive_id" do
    queries = [
      "case when drive_id is not null and lead(drive_id) over w is not null " <>
        "then 'drive_start' else 'something' end",
      "case when lead(drive_id) over win is not null then 1 end",
      "case when lag(p.drive_id, 1) over (order by date) is null then 1 end",
      "coalesce(lead(drive_id) over (order by coalesce(date, now())), 0)"
    ]

    for query <- queries do
      assert uncompared_drive_id_windows(query) != [], query
    end
  end

  test "detector accepts a drive_id window compared with the row's drive_id" do
    queries = [
      "case when drive_id is not null and lead(drive_id) over w = drive_id " <>
        "then 'drive_start' else 'something' end",
      "case when lead(drive_id) over win = drive_id then 1 end",
      "case when p.drive_id = lag(p.drive_id) over (order by date) then 1 end",
      "case when lag(drive_id) over (order by coalesce(date, now())) = drive_id then 1 end",
      "case when lead(drive_id) over w <> drive_id then 1 end",
      "case when lead(drive_id) over w is distinct from drive_id then 1 end",
      "case when drive_id is not distinct from lag(drive_id, 1) over w then 1 end"
    ]

    for query <- queries do
      assert uncompared_drive_id_windows(query) == [], query
    end
  end

  defp dashboard_directory_queries do
    @dashboard_directory
    |> Path.join("**/*.json")
    |> Path.wildcard()
    |> Enum.flat_map(&dashboard_queries/1)
  end

  defp dashboard_queries(path) do
    path
    |> File.read!()
    |> Jason.decode!()
    |> collect_queries()
    |> Enum.map(&{path, &1})
  end

  defp collect_queries(%{} = value) do
    own_queries =
      value
      |> Map.take(@query_keys)
      |> Map.values()
      |> Enum.filter(&is_binary/1)

    child_queries =
      value
      |> Map.values()
      |> Enum.flat_map(&collect_queries/1)

    own_queries ++ child_queries
  end

  defp collect_queries(values) when is_list(values), do: Enum.flat_map(values, &collect_queries/1)
  defp collect_queries(_value), do: []

  defp normalize(query) do
    query
    |> String.downcase()
    |> String.replace(~r/\s+/, " ")
  end

  defp unfiltered_latest_position_blocks(query) do
    normalized =
      query
      |> normalize()
      |> String.replace(~r/\bextract\s*\(\s*epoch\s+from\b/, "extract(epoch_from")

    @latest_position_block
    |> Regex.scan(normalized)
    |> List.flatten()
    |> Enum.reject(&String.contains?(&1, "ideal_battery_range_km is not null"))
  end

  defp uncompared_drive_id_windows(query) do
    @drive_id_window
    |> Regex.scan(normalize(query), capture: ["compared_before", "window", "compared_after"])
    |> Enum.filter(fn [compared_before, _window, compared_after] ->
      compared_before == "" and compared_after == ""
    end)
    |> Enum.map(fn [_compared_before, window, _compared_after] -> window end)
  end
end
