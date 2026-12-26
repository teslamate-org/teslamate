defmodule TeslaMate.Contract.PollingIntervals do
  @moduledoc """
  The seconds between two polls of the car, from the `POLLING_*` variables.

  A case varies `env`. The result lists every interval; with `sleeps`, the label
  of a car, `asleep_again` has the seconds until the next poll after each of
  three polls that find it asleep still.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle

  @impl true
  def run(given) do
    [sleeps] = Contract.take!(given, [], ["sleeps"])
    if sleeps, do: Map.put(intervals(), :asleep_again, asleep_again(sleeps)), else: intervals()
  end

  defp asleep_again(label) do
    car = label |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)
    {:ok, :start, data, _actions} = Vehicle.init(car: car, deps_clock: Vehicle.Clock.Real)
    # Dated, so that the state it starts is, too.
    drive_state = %TeslaApi.Vehicle.State.Drive{timestamp: 1_704_067_200_000}
    poll = {:update, {:asleep, %TeslaApi.Vehicle{state: "asleep", drive_state: drive_state}}}
    {:next_state, state, data, _actions} = Vehicle.handle_event(:internal, poll, :start, data)

    {seconds, _state} =
      Enum.map_reduce(1..3, {state, data}, fn _poll, {state, data} ->
        {state, data, actions} =
          case Vehicle.handle_event(:internal, poll, state, data) do
            {:keep_state_and_data, actions} -> {state, data, actions}
            {:next_state, state, data, actions} -> {state, data, actions}
          end

        [ms] = for {:state_timeout, ms, :fetch} <- List.wrap(actions), do: ms
        {ms / 1000, {state, data}}
      end)

    seconds
  end

  defp intervals do
    %{
      asleep: Vehicle.asleep_interval(),
      charging: Vehicle.charging_interval(),
      driving: Vehicle.driving_interval(),
      online: Vehicle.online_interval(),
      default: Vehicle.default_interval(),
      minimum: Vehicle.minimum_interval()
    }
  end
end
