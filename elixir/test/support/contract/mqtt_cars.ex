defmodule TeslaMate.Contract.MqttCars do
  @moduledoc """
  The cars whose values are published.

  `given`: `logged`, the cars that have a logger when TeslaMate starts;
  `settings`, those of the configuration (`namespace`, `discovery`,
  `discovery_prefix`); `added`, cars whose logger is started later; and
  `refused`, true if the broker refuses everything.

  The result lists the cars that are published `at_start` and, with `added`,
  `later`, by label, and the discovery topics that were `emptied` for cars
  without a logger.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Log, Vehicles}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Mqtt.PubSub
  alias TeslaMate.Vehicles.Vehicle.Summary

  @vehicles Module.concat(__MODULE__, Vehicles)

  defmodule Broker do
    @moduledoc "Notes the device configs that are emptied."
    use Agent

    def start_link(answer), do: Agent.start_link(fn -> {answer, []} end, name: __MODULE__)

    def publish(topic, message, _opts) do
      Agent.get_and_update(__MODULE__, fn {answer, emptied} ->
        emptied? = message == "" and topic =~ "/device/"
        {answer, {answer, if(emptied?, do: [topic | emptied], else: emptied)}}
      end)
    end

    def emptied, do: Agent.get(__MODULE__, fn {_answer, emptied} -> emptied end)
  end

  @impl true
  def run(given) do
    [logged, settings, added, refused?] =
      Contract.take!(given, ["logged", "settings"], ["added", "refused"])

    settings = Enum.map(settings, fn {key, value} -> {String.to_atom(key), value} end)
    start_supervised!({Broker, if(refused?, do: {:error, :disconnected}, else: :ok)})

    start_supervised!(
      {VehiclesMock, name: @vehicles, pid: self(), summaries: Enum.map(logged, &summary/1)}
    )

    opts = [name: __MODULE__, deps_vehicles: {VehiclesMock, @vehicles}, deps_publisher: Broker]
    pubsub = start_supervised!({PubSub, settings ++ opts})
    at_start = published(pubsub)

    # On start this runs in a task of its own, which nothing waits for.
    if settings[:discovery], do: PubSub.clear_removed_vehicles(summaries(), settings ++ opts)

    result = %{at_start: at_start, emptied: Enum.uniq(emptied())}
    if added, do: Map.put(result, :later, add(added, logged, pubsub)), else: result
  end

  defp add(added, logged, pubsub) do
    :ok = VehiclesMock.set_summaries(@vehicles, Enum.map(logged ++ added, &summary/1))
    send(pubsub, {Vehicles, :vehicles_changed})
    published(pubsub)
  end

  defp summaries, do: VehiclesMock.list(@vehicles)
  defp summary(label), do: %Summary{car: label |> Database.id!() |> Log.get_car!()}

  defp published(pubsub) do
    pubsub
    |> :sys.get_state()
    |> Map.fetch!(:supervisor)
    |> Supervisor.which_children()
    |> Enum.map(fn {car_id, pid, _type, _modules} ->
      # The subscriber cleans up on start.
      :sys.get_state(pid)
      Database.label("cars", car_id)
    end)
    |> Enum.sort()
  end

  # The id in a topic is the one of the case, negative and without a meaning.
  defp emptied do
    Broker.emptied()
    |> Enum.map(fn topic ->
      Regex.replace(~r/-\d+/, topic, &Database.label("cars", String.to_integer(&1)))
    end)
    |> Enum.sort()
  end
end
