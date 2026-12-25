defmodule TeslaMate.Contract.PositionStoring do
  @moduledoc """
  The position TeslaMate stores of a parked car every few minutes, so that its
  battery level and range are known over time.

  `given`: `car`, a label, the `state` of the logger when it is due and `poll`,
  the last answer of Tesla. The result has the seconds until the next one,
  null if none follows.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle

  @impl true
  def run(given) do
    [car, state, poll] = Contract.take!(given, ["car", "state", "poll"])
    car = car |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)

    {:ok, :start, data, _actions} = Vehicle.init(car: car)
    data = %{data | last_response: TeslaApi.Vehicle.result(poll)}
    due = {:timeout, :store_position}

    case Vehicle.handle_event(due, :store_position, state(state), data) do
      {:keep_state_and_data, {^due, ms, :store_position}} -> %{next_in_s: div(ms, 1000)}
      :keep_state_and_data -> %{next_in_s: nil}
    end
  end

  defp state("suspended"), do: {:suspended, :online}
  defp state("asleep"), do: {:asleep, 30}
  defp state(state) when state in ~w(online charging driving updating), do: String.to_atom(state)
end
