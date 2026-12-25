defmodule TeslaMate.Contract.PollingIntervals do
  @moduledoc """
  The seconds between two polls of the car, from the `POLLING_*` variables.

  `given` is empty: a case varies `env`. The result lists every interval.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.Contract
  alias TeslaMate.Vehicles.Vehicle

  @impl true
  def run(given) do
    [] = Contract.take!(given, [])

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
