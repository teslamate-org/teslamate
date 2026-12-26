defmodule TeslaMate.Contract.VehicleDiscovery do
  @moduledoc """
  Which cars TeslaMate logs: those of the Tesla account, or the known ones if
  Tesla does not answer.

  `given`: `signed_in`, whether there are tokens, and `reload`, true if the
  user reloads the vehicles after the start. `switch` switches the logging of
  a car on or off instead: `{"car": <label>, "enabled": false}`; TeslaMate then
  starts all loggers again, with what Tesla answers.

  `cannot_start` names cars, by VIN, whose logger does not start.
  `added_meanwhile: true` means that another reload stores the new car at the
  same moment, and `kill: true` that a logger asks for all loggers to be started
  again, as its car is unknown to Tesla (scenario `kill`). `crashes` is how
  often the logger of a car crashes, one crash right after the other.

  The result names the cars whose logger runs after the start and, with
  `reload`, the outcome: the cars whose logger was added, or an error;
  `announced` tells whether MQTT and the web interface learn of new loggers.
  `shown: true` adds the cars in the order they are shown. With `crashes`, it
  tells whether all loggers were started again (`all_restarted`).
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised: 1, start_supervised!: 1, on_exit: 1]
  import Mock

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
    def init(%Car{vin: vin} = car) do
      if vin in Application.get_env(:teslamate, __MODULE__, []),
        do: {:stop, :no_database},
        else: {:ok, car}
    end

    @impl true
    def handle_call(:busy?, _from, car), do: {:reply, false, car}

    def handle_call(:summary, _from, car),
      do: {:reply, %TeslaMate.Vehicles.Vehicle.Summary{car: car, state: :online}, car}
  end

  @impl true
  def run(given) do
    [signed_in?, reload?, switch, shown?, added_meanwhile?, kill?, cannot_start, crashes] =
      Contract.take!(
        given,
        ["signed_in"],
        ["reload", "switch", "shown", "added_meanwhile", "kill", "cannot_start", "crashes"]
      )

    # The session renews its tokens on start otherwise, see api_session.
    Application.put_env(:teslamate, :disable_token_refresh, true)
    on_exit(fn -> Application.delete_env(:teslamate, :disable_token_refresh) end)

    if cannot_start, do: Application.put_env(:teslamate, __MODULE__.Logger, cannot_start)
    on_exit(fn -> Application.delete_env(:teslamate, __MODULE__.Logger) end)

    start_supervised!(TeslaMate.Vault)
    if signed_in?, do: :ok = Auth.save(%{token: "access-1", refresh_token: "refresh-1"})
    start_supervised!(Api)

    start_vehicles()
    result = %{logged: logged()}
    result = if shown?, do: Map.put(result, :shown, shown()), else: result

    cond do
      switch ->
        switch(switch)
        Map.put(result, :logged_after_switch, logged())

      kill? ->
        kill()
        Map.put(result, :logged_after_kill, logged())

      crashes ->
        Map.merge(result, crash(crashes))

      added_meanwhile? ->
        # The car is there already, but the first look does not find it.
        looks = :counters.new(1, [])

        get_car_by = fn key ->
          :counters.add(looks, 1, 1)
          if :counters.get(looks, 1) <= 3, do: nil, else: passthrough([key])
        end

        with_mock(Log, [:passthrough], [get_car_by: get_car_by], do: reload(result, reload?))

      true ->
        reload(result, reload?)
    end
  end

  # What goes wrong here keeps TeslaMate from starting.
  defp start_vehicles do
    case start_supervised({Vehicles, vehicle: __MODULE__.Logger}) do
      {:ok, _pid} -> :ok
      {:error, {{error, _stacktrace}, _child}} -> raise Exception.normalize(:error, error)
    end
  end

  defp crash(times) do
    vehicles = Process.whereis(Vehicles)

    for _n <- 1..times do
      [{_id, pid, _type, _modules} | _others] = loggers()
      true = Process.exit(pid, :kill)
      wait_until(fn -> running?(pid) end)
    end

    %{all_restarted: Process.whereis(Vehicles) != vehicles, logged_after_crashes: logged()}
  end

  defp running?(crashed) do
    not Process.alive?(crashed) and
      Enum.all?(loggers(), fn {_id, pid, _type, _modules} -> is_pid(pid) and pid != crashed end)
  catch
    :exit, _reason -> false
  end

  defp loggers, do: Vehicles |> GenServer.call(:supervisor) |> Supervisor.which_children()

  defp kill do
    ref = Vehicles |> Process.whereis() |> Process.monitor()
    true = Vehicles.kill()

    receive do
      {:DOWN, ^ref, :process, _pid, :killed} -> :ok
    after
      5_000 -> raise "the loggers are not stopped"
    end

    wait_until(fn -> Process.whereis(Vehicles) end)
  end

  defp wait_until(reached?, attempts \\ 500)
  defp wait_until(_reached?, 0), do: raise("the loggers are not started again")

  defp wait_until(reached?, attempts) do
    unless reached?.() do
      Process.sleep(2)
      wait_until(reached?, attempts - 1)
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
      :ok = Vehicles.subscribe()

      outcome =
        case Vehicles.discover() do
          {:ok, cars} -> %{added: Enum.map(cars, & &1.vin)}
          {:error, %Ecto.Changeset{} = changeset} -> %{error: Contract.errors(changeset)}
          {:error, {reason, _child}} -> %{error: reason}
          {:error, reason} -> %{error: reason}
        end

      Map.merge(result, %{
        reload: Map.put(outcome, :announced, announced?()),
        logged_after_reload: logged()
      })
    else
      result
    end
  end

  defp announced? do
    receive do
      {Vehicles, :vehicles_changed} -> true
    after
      0 -> false
    end
  end

  # By VIN, as a car the case adds has no label.
  defp logged do
    loggers()
    |> Enum.map(fn {id, _pid, _type, _modules} -> Log.get_car!(id).vin end)
    |> Enum.sort()
  end
end
