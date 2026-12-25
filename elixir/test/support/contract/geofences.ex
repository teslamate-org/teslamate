defmodule TeslaMate.Contract.Geofences do
  @moduledoc """
  Geofences and the drives and charging processes assigned to them.

  `given` is one of

    * `create`: the attributes of a new geofence
    * `update`: `{"id": <label>, ...}`, the attributes that change
    * `delete`: a label
    * `find`: coordinates
    * `list`: true
    * `count_charges_without_costs`: the coordinates and the radius

  The result is `"ok"`, for `find` the name of the geofence or null, for `list`
  the names in the order they are shown, for the last one a number, or
  `{"error": <messages by field>}`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Locations}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Locations.GeoFence

  @impl true
  def run(given) do
    optional = ["create", "update", "delete", "find", "list", "count_charges_without_costs"]
    given |> Contract.take!([], optional) |> run_one()
  end

  defp run_one([nil, nil, nil, nil, true, nil]),
    do: Enum.map(Locations.list_geofences(), & &1.name)

  defp run_one([nil, nil, nil, nil, nil, %{} = area]) do
    area
    |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
    |> Locations.count_charging_processes_without_costs()
  end

  defp run_one([create, update, delete, find, nil, nil]) do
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
