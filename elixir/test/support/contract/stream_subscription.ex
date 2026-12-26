defmodule TeslaMate.Contract.StreamSubscription do
  @moduledoc """
  The id a car's stream is requested with.

  `given`: `car`, a label. The result is the id: the car's `vid` or its `vin`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle

  defmodule Api do
    @moduledoc "Answers that the car is online, and reports the stream it asks for."
    def get_vehicle(_parent, id), do: {:ok, %TeslaApi.Vehicle{id: id, state: "online"}}

    def stream(parent, id, _receiver) do
      send(parent, {:stream, id})
      {:ok, nil}
    end
  end

  @impl true
  def run(given) do
    [id] = Contract.take!(given, ["car"])
    car = id |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)

    vehicle =
      start_supervised!(
        {Vehicle, name: __MODULE__.Vehicle, car: car, deps_api: {__MODULE__.Api, self()}}
      )

    receive do
      {:stream, id} ->
        # Between two events, so that it is not stopped inside a query.
        :ok = :sys.suspend(vehicle)
        id
    after
      5_000 -> raise "the vehicle did not request a stream"
    end
  end
end
