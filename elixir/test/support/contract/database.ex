defmodule TeslaMate.Contract.Database do
  @moduledoc """
  The database of a contract case: the rows it starts with and what the
  operation changed.

  Rows are written and read as JSON by Postgres itself
  (`jsonb_populate_record`, `to_jsonb`), so a value means the same to every
  reader of a contract, whatever its database driver makes of a type.

  ## Rows

  A row names only the columns that matter; the others get the column's
  default. `inserted_at` and `updated_at` are filled in, and left out of the
  changes. The table `settings` holds one row in every database: a case
  without one starts with the defaults.

  An id is a label, `<table>_<n>`, in the id column and wherever a row refers
  to another one, as in the characterization goldens. It stands for the id
  `#{-30_000} + n`: negative, so it cannot clash with an id a sequence hands
  out, and ascending in n, as some queries order by id.

  ## Changes

      {"drives": {"inserted": [...], "updated": {"drives_1": {...}}, "deleted": ["drives_2"]}}

  Only tables that changed, only the kinds of change that occurred. An
  updated row lists its changed columns with their new values. An inserted
  row lists its columns that are not null; its id is `new_<table>_<n>`, the
  n-th new row of the table by id, also where another row refers to it.

  Rows the database held before the case are left out, so that a case can run
  on a database in use without reading all of it.
  """

  alias TeslaMate.Repo

  @id_base -30_000

  # In the order of their foreign keys. Drives and positions refer to each
  # other: a drive gets its positions once they are there.
  @tables ~w(settings car_settings cars geofences addresses drives positions charging_processes
             charges states updates terrain_elevation_queue)

  @drive_positions ~w(start_position_id end_position_id)

  @timestamps ~w(inserted_at updated_at)
  @timestamped ~w(settings cars geofences addresses)
  @timestamp "2000-01-01T00:00:00"

  @references %{
    "car_id" => "cars",
    "settings_id" => "car_settings",
    "drive_id" => "drives",
    "position_id" => "positions",
    "start_position_id" => "positions",
    "end_position_id" => "positions",
    "address_id" => "addresses",
    "start_address_id" => "addresses",
    "end_address_id" => "addresses",
    "geofence_id" => "geofences",
    "start_geofence_id" => "geofences",
    "end_geofence_id" => "geofences",
    "charging_process_id" => "charging_processes"
  }

  @doc """
  Inserts the rows of the case. Returns the highest id each table held before,
  for `snapshot/1`.
  """
  def seed!(database) do
    case Map.keys(database) -- @tables do
      [] -> :ok
      unknown -> raise ArgumentError, "unknown tables: #{Enum.join(unknown, ", ")}"
    end

    Repo.query!("DELETE FROM settings")
    database = Map.put_new(database, "settings", [%{"id" => "settings_1"}])

    for table <- @tables, row <- Map.get(database, table, []) do
      row = if table == "drives", do: Map.drop(row, @drive_positions), else: row
      insert!(table, resolve(row))
    end

    for drive <- Map.get(database, "drives", []),
        column <- @drive_positions,
        label = drive[column] do
      Repo.query!("UPDATE drives SET #{column} = $1 WHERE id = $2", [id!(label), id!(drive["id"])])
    end

    Map.new(@tables, fn table ->
      %Postgrex.Result{rows: [[id]]} =
        Repo.query!(
          "SELECT coalesce(max(#{key(table)}), 0) FROM #{table} WHERE #{key(table)} > 0"
        )

      {table, id}
    end)
  end

  @doc """
  The rows of the case by table and id: those it started with and those added
  since, which have an id above `highest_ids`.
  """
  def snapshot(highest_ids) do
    Map.new(@tables, fn table ->
      key = key(table)

      %Postgrex.Result{rows: rows} =
        Repo.query!("SELECT to_jsonb(t) FROM #{table} t WHERE #{key} < 0 OR #{key} > $1", [
          highest_ids[table]
        ])

      {table, Map.new(rows, fn [row] -> {row[key], Map.drop(row, @timestamps)} end)}
    end)
  end

  @doc "What changed between two snapshots."
  def changes(before, now) do
    labels = labels(before, now)

    for table <- @tables,
        change = change(table, before[table], now[table], labels),
        change != %{},
        into: %{},
        do: {table, change}
  end

  @doc "The id a label stands for."
  def id!(label) do
    case Regex.run(~r/^\w+_(\d+)$/, label) do
      [_match, n] -> @id_base + String.to_integer(n)
      nil -> raise ArgumentError, "not an id label: #{inspect(label)}"
    end
  end

  @doc "The label of a row of the table that the case started with."
  def label(_table, nil), do: nil
  def label(table, id) when id < 0, do: "#{table}_#{id - @id_base}"

  @doc """
  The message with the ids of the case as `$id_<n>`, the n of their labels, and
  the id of a drive or charge the operation added as `$id`.
  """
  def label_ids(message) do
    message
    |> String.replace(~r/-2\d{4}\b/, &"$id_#{String.to_integer(&1) - @id_base}")
    |> String.replace(~r/\b(drive|charging process) \d+/, "\\1 $id")
  end

  # A queue entry has no id of its own: it is its drive's.
  defp key("terrain_elevation_queue"), do: "drive_id"
  defp key(_table), do: "id"

  defp insert!(table, row) do
    row =
      if table in @timestamped,
        do: Map.merge(Map.new(@timestamps, &{&1, @timestamp}), row),
        else: row

    columns = Enum.map_join(row, ", ", fn {column, _value} -> ~s("#{column}") end)

    Repo.query!(
      "INSERT INTO #{table} (#{columns}) " <>
        "SELECT #{columns} FROM jsonb_populate_record(NULL::#{table}, $1::jsonb)",
      [row]
    )
  end

  defp resolve(row) do
    Map.new(row, fn
      {column, label} when column == "id" or is_map_key(@references, column) ->
        {column, label && id!(label)}

      other ->
        other
    end)
  end

  defp labels(before, now) do
    for table <- @tables, into: %{} do
      new = (Map.keys(now[table]) -- Map.keys(before[table])) |> Enum.sort()
      new = new |> Enum.with_index(1) |> Map.new(fn {id, n} -> {id, "new_#{table}_#{n}"} end)
      {table, new}
    end
  end

  defp change(table, before, now, labels) do
    # An entry of the queue is named by its drive, which is not new to it.
    named = if table == "terrain_elevation_queue", do: "drives", else: table

    inserted =
      for {id, row} <- Enum.sort(now), not is_map_key(before, id) do
        row
        |> Map.reject(fn {_column, value} -> is_nil(value) end)
        |> relabel(table, labels)
      end

    updated =
      for {id, row} <- now, old = before[id], old != row, into: %{} do
        changed = Map.reject(row, fn {column, value} -> old[column] == value end)
        {label_in(labels, named, id), relabel(changed, table, labels)}
      end

    deleted = for {id, _row} <- Enum.sort(before), not is_map_key(now, id), do: label(named, id)

    %{"inserted" => inserted, "updated" => updated, "deleted" => deleted}
    |> Map.reject(fn {_kind, rows} -> Enum.empty?(rows) end)
  end

  defp relabel(row, table, labels) do
    Map.new(row, fn
      {"id", id} ->
        {"id", label_in(labels, table, id)}

      {column, id} when is_map_key(@references, column) ->
        {column, label_in(labels, @references[column], id)}

      other ->
        other
    end)
  end

  defp label_in(_labels, _table, nil), do: nil
  defp label_in(labels, table, id), do: labels[table][id] || label(table, id)
end
