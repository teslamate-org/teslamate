defmodule TeslaMate.Contract.VehicleDiscovery do
  @moduledoc """
  Which cars TeslaMate logs: those of the Tesla account, or the known ones if
  Tesla does not answer.

  `given`: `signed_in`, whether there are tokens, and `reload`, true if the
  user reloads the vehicles after the start. `switch` switches the logging of
  a car on or off instead: `{"car": <label>, "enabled": false}`; TeslaMate then
  starts all loggers again, with what Tesla answers.

  The result names the cars whose logger runs after the start and, with
  `reload`, the outcome: the cars whose logger was added, or an error.
  `shown: true` adds the cars in the order they are shown.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1, on_exit: 1]

  alias TeslaMate.{Api, Auth, Contract, Log, Settings, Vehicles}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Log.Car

  defmodule Logger do
    @moduledoc "Runs in place of a car's logger."
    use GenServer

    def child_spec(car: %Car{id: id} = car) do
      %{id: id, start: {GenServer, :start_link, [__MODULE__, car, [name: :"#{id}"]]}}
    end

    @impl true
    def init(car), do: {:ok, car}

    @impl true
    def handle_call(:busy?, _from, car), do: {:reply, false, car}

    def handle_call(:summary, _from, car),
      do: {:reply, %TeslaMate.Vehicles.Vehicle.Summary{car: car, state: :online}, car}
  end

  @impl true
  def run(given) do
    [signed_in?, reload?, switch, shown?] =
      Contract.take!(given, ["signed_in"], ["reload", "switch", "shown"])

    # The session renews its tokens on start otherwise, see api_session.
    Application.put_env(:teslamate, :disable_token_refresh, true)
    on_exit(fn -> Application.delete_env(:teslamate, :disable_token_refresh) end)

    start_supervised!(TeslaMate.Vault)
    if signed_in?, do: :ok = Auth.save(%{token: "access-1", refresh_token: "refresh-1"})
    start_supervised!(Api)

    start_supervised!({Vehicles, vehicle: __MODULE__.Logger})
    result = %{logged: logged()}
    result = if shown?, do: Map.put(result, :shown, shown()), else: result

    if switch do
      switch(switch)
      Map.put(result, :logged_after_switch, logged())
    else
      reload(result, reload?)
    end
  end

  defp switch(%{"car" => car, "enabled" => enabled?}) do
    {:ok, _settings} =
      car
      |> Database.id!()
      |> Log.get_car!()
      |> Settings.get_car_settings!()
      |> Settings.update_car_settings(%{enabled: enabled?})
  end

  defp shown, do: Enum.map(Vehicles.list(), & &1.car.vin)

  defp reload(result, reload?) do
    if reload? do
      outcome =
        case Vehicles.discover() do
          {:ok, cars} -> %{added: Enum.map(cars, & &1.vin)}
          {:error, %Ecto.Changeset{} = changeset} -> %{error: Contract.errors(changeset)}
          {:error, reason} -> %{error: reason}
        end

      Map.merge(result, %{reload: outcome, logged_after_reload: logged()})
    else
      result
    end
  end

  # By VIN, as a car the case adds has no label.
  defp logged do
    Vehicles
    |> GenServer.call(:supervisor)
    |> Supervisor.which_children()
    |> Enum.map(fn {id, _pid, _type, _modules} -> Log.get_car!(id).vin end)
    |> Enum.sort()
  end
end
