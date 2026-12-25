defmodule TeslaMate.Contract.Charging do
  @moduledoc """
  What a charging process comes to: energy, cost and the car's efficiency.

  `given`: `charging_process`, a label, and `steps`, which run in order:

    * `"complete"` — the car stopped charging
    * `{"create_geofence": {...}}` — the user adds a geofence
    * `{"calculate_costs": <geofence>}` — the user has the costs of the
      charging processes at a geofence calculated that have none; the
      geofence is a label or the name of one created before

  The charging process is loaded before the first step and completed as it
  was then, like the vehicle, which holds it for as long as the car charges.

  The result lists the outcome of each step.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Locations, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Locations.GeoFence
  alias TeslaMate.Log.ChargingProcess

  @impl true
  def run(given) do
    [id, steps] = Contract.take!(given, ["charging_process", "steps"])

    charging_process =
      ChargingProcess
      |> Repo.get!(Database.id!(id))
      |> Repo.preload([:car, :address, :geofence, :position])

    Enum.map(steps, &step(&1, charging_process))
  end

  defp step("complete", charging_process) do
    {:ok, %ChargingProcess{}} = Log.complete_charging_process(charging_process)
    "ok"
  end

  defp step(%{"create_geofence" => attrs}, _charging_process) do
    {:ok, %GeoFence{}} = Locations.create_geofence(attrs)
    "ok"
  end

  defp step(%{"calculate_costs" => geofence}, _charging_process) do
    geofence =
      Repo.get_by(GeoFence, name: geofence) || Repo.get!(GeoFence, Database.id!(geofence))

    :ok = Locations.calculate_charge_costs(geofence)
    "ok"
  end
end
