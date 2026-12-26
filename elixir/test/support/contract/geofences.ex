defmodule TeslaMate.Contract.Geofences do
  @moduledoc """
  Geofences and the drives and charging processes assigned to them.

  `given` is one of

    * `create`: the attributes of a new geofence
    * `update`: `{"id": <label>, ...}`, the attributes that change
    * `delete`: a label
    * `find`: coordinates
    * `list`: the names of the geofences, with `collation`, the sort order of
      the database: it comes with the language the server was set up in and must
      not matter
    * `count_charges_without_costs`: the coordinates and the radius

  The result is `"ok"`, for `find` the name of the geofence or null, for `list`
  the names in the order they are shown, for the last one a number, or
  `{"error": <messages by field>}`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Locations, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Locations.GeoFence

  @impl true
  def run(%{"list" => _} = given) do
    [names, collation] = Contract.take!(given, ["list", "collation"])
    list(names, collation)
  end

  def run(given) do
    optional = ["create", "update", "delete", "find", "count_charges_without_costs"]
    given |> Contract.take!([], optional) |> run_one()
  end

  # In a temporary table, which comes before the real one, on a connection of its
  # own: a statement that was prepared before the sort order of a column changed
  # fails afterwards, also in the tests that follow.
  defp list(names, collation) do
    repo = start_supervised!({Repo, name: nil, pool: DBConnection.ConnectionPool, pool_size: 1})
    shared_repo = Repo.put_dynamic_repo(repo)

    Repo.query!("CREATE TEMPORARY TABLE geofences (LIKE geofences INCLUDING DEFAULTS)")

    Repo.query!("""
    ALTER TABLE pg_temp.geofences ALTER COLUMN name TYPE varchar(255) COLLATE "#{collation}"
    """)

    for name <- names, do: Repo.insert!(%GeoFence{name: name, latitude: 1, longitude: 2})
    listed = Enum.map(Locations.list_geofences(), & &1.name)

    Repo.put_dynamic_repo(shared_repo)
    listed
  end

  defp run_one([nil, nil, nil, nil, %{} = area]) do
    area
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
    |> Locations.count_charging_processes_without_costs()
  end

  defp run_one([create, update, delete, find, nil]) do
    case [create, update, delete, find] do
      [%{} = attrs, nil, nil, nil] ->
        attrs |> Locations.create_geofence() |> outcome()

      [nil, %{"id" => id} = attrs, nil, nil] ->
        id |> geofence() |> Locations.update_geofence(Map.delete(attrs, "id")) |> outcome()

      [nil, nil, id, nil] when is_binary(id) ->
        id |> geofence() |> Locations.delete_geofence() |> outcome()

      [nil, nil, nil, %{"latitude" => lat, "longitude" => lng}] ->
        with %GeoFence{name: name} <-
               Locations.find_geofence(%{latitude: lat, longitude: lng}),
             do: name
    end
  end

  defp geofence(id), do: id |> Database.id!() |> Locations.get_geofence!()

  defp outcome({:ok, %GeoFence{}}), do: "ok"
  defp outcome({:error, %Ecto.Changeset{} = changeset}), do: %{error: Contract.errors(changeset)}
end
