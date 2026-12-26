defmodule TeslaMate.Contract.FallingAsleep do
  @moduledoc """
  What keeps TeslaMate from leaving a parked car alone, so that it can fall
  asleep, when the user suspends the logging. The same rules hold when TeslaMate
  suspends it on its own (scenarios `suspend_idle_*`).

  `given`: `car`, a label, whose settings count, and `vehicle`, what differs from
  a parked and locked car in Tesla's answer. The result is `"ok"` or
  `{"error": <reason>}`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle

  @parked %{
    "id" => 1001,
    "vehicle_id" => 2001,
    "state" => "online",
    "drive_state" => %{
      "timestamp" => 1_704_067_200_000,
      "latitude" => 52.5,
      "longitude" => 13.4,
      "power" => 0
    },
    "charge_state" => %{},
    "climate_state" => %{},
    "vehicle_state" => %{"locked" => true, "odometer" => 1000.0},
    "vehicle_config" => %{}
  }

  defmodule Tesla do
    @moduledoc "Answers in place of Tesla."
    def get_vehicle_with_state(_id), do: {:ok, Process.get(__MODULE__)}
  end

  @impl true
  def run(given) do
    [car, differs] = Contract.take!(given, ["car", "vehicle"])
    car = car |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)

    {:ok, :start, data, _actions} =
      Vehicle.init(car: car, deps_api: Tesla, deps_clock: Vehicle.Clock.Real)

    vehicle = Map.merge(@parked, differs, fn _part, parked, given -> Map.merge(parked, given) end)
    Process.put(Tesla, TeslaApi.Vehicle.result(vehicle))

    user = {self(), make_ref()}

    actions =
      case Vehicle.handle_event({:call, user}, :suspend_logging, :online, data) do
        {:next_state, {:suspended, :online}, _data, actions} -> actions
        {:keep_state_and_data, reply} -> [reply]
      end

    [reply] = for {:reply, ^user, reply} <- actions, do: reply
    with {:error, reason} <- reply, do: %{error: reason}
  end
end
