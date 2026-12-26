defmodule TeslaMate.Contract.FailureLimits do
  @moduledoc """
  How many failed requests a service may have before TeslaMate leaves it alone,
  within which time, and for how long. What TeslaMate does then is the subject of
  the contracts `address_repair` and `terrain`, and of the characterization
  scenarios `vehicle_health_*` and `vehicle_not_found_*`.

  `given`: `service` and `failures_at_min`, the minutes at which its requests
  fail:

    * `"car"` — the data of a car, whose logger then counts as unhealthy
    * `"car_not_found"` — a car Tesla does not know, after which the loggers are
      started again
    * `"account"` — requests Tesla refuses with the tokens, after which the user
      is signed out
    * `"addresses"` and `"elevations"` — Nominatim and the elevation data

  The result has the minute from which the service is left alone, `from_min`, null
  if it is not, and after how many minutes it is asked again, `for_min`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock

  alias TeslaMate.{Api, Contract, Log, Repair, Repo, Terrain, Vault}
  alias TeslaMate.Vehicles.Vehicle

  defmodule Services do
    @moduledoc "Answers in place of the elevation data and the stored tokens."

    def get_elevation(_latitude, _longitude, _opts), do: {:ok, 34}
    def get_tokens, do: nil
  end

  @impl true
  def run(given) do
    [service, failures] = Contract.take!(given, ["service", "failures_at_min"])
    clock = start_supervised!({Agent, fn -> %{min: 0, for_ms: nil} end})

    with_mock :fuse_time, [:passthrough],
      monotonic_time: fn -> native(Agent.get(clock, & &1.min)) end,
      send_after: fn ms, receiver, message ->
        # The library sets a timer of its own every minute to check its alarms.
        if match?({:reset, _breaker}, message) do
          Agent.update(clock, &%{&1 | for_ms: ms})
          make_ref()
        else
          passthrough([ms, receiver, message])
        end
      end do
      breaker = breaker(service)
      on_exit(fn -> :fuse.remove(breaker) end)

      from = Enum.find(failures, &(fail(breaker, &1, clock) == :blown))
      for_ms = Agent.get(clock, & &1.for_ms)
      %{from_min: from, for_min: for_ms && for_ms / 60_000}
    end
  end

  @impl true
  def logged(message), do: String.replace(message, inspect(__MODULE__), inspect(Terrain))

  defp fail(breaker, at_min, clock) do
    Agent.update(clock, &%{&1 | min: at_min})
    :ok = :fuse.melt(breaker)
    :fuse.ask(breaker, :sync)
  end

  # Set up by the code that asks the service.
  defp breaker("car"), do: :"#{Vehicle}_#{logger()}_api_error"
  defp breaker("car_not_found"), do: :"#{Vehicle}_#{logger()}_not_found"

  defp breaker("account") do
    start_supervised!(Vault)
    start_supervised!({Api, name: __MODULE__, auth: Services})
    :"#{__MODULE__}.unauthorized"
  end

  defp breaker("elevations") do
    :fuse.remove(__MODULE__)
    start_supervised!({Terrain, name: __MODULE__, deps_srtm: Services})
    {:ok, 34} = Terrain.await_elevation(__MODULE__, {52.5, 13.4})
    __MODULE__
  end

  defp breaker("addresses") do
    :fuse.remove(:addr_fuse)
    # Nominatim knows no address there, which is no failure.
    unknown = {:error, {:geocoding_failed, "Unable to geocode"}}

    with_mock GeocoderMock, [:passthrough],
      reverse_lookup: fn _latitude, _longitude, _language -> unknown end do
      {:noreply, _state} = Repair.handle_cast(:repair, %Repair.State{limit: 1})
    end

    :addr_fuse
  end

  defp logger do
    [car] = Log.list_cars()
    {:ok, :start, _data, _actions} = Vehicle.init(car: Repo.preload(car, :settings))
    car.id
  end

  defp native(min), do: System.convert_time_unit(round(min * 60_000), :millisecond, :native)
end
