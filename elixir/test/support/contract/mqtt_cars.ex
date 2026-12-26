defmodule TeslaMate.Contract.MqttCars do
  @moduledoc """
  The cars whose values are published.

  `given`: `logged`, the cars that have a logger when TeslaMate starts;
  `settings`, those of the configuration (`namespace`, `discovery`,
  `discovery_prefix`); `added`, cars whose logger is started later; and
  `refused`, true if the broker refuses everything.

  The result lists the cars that are published `at_start` and, with `added`,
  `later`, by label. With discovery it lists the topics of the devices that were
  `emptied` for cars without a logger, and of those `discovered` once a car
  reports its values, each with the address its page in Home Assistant links to.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import Mock

  alias TeslaMate.{Contract, Log, Mqtt, Vehicles}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Mqtt.PubSub
  alias TeslaMate.Vehicles.Vehicle.Summary

  @vehicles Module.concat(__MODULE__, Vehicles)

  defmodule Broker do
    @moduledoc "Notes the device configs that are published or emptied, and by which process."
    use Agent

    def start_link(answer), do: Agent.start_link(fn -> {answer, []} end, name: __MODULE__)

    def publish(topic, message, _opts) do
      publisher = self()

      Agent.get_and_update(__MODULE__, fn {answer, devices} ->
        device? = topic =~ "/device/"

        {answer,
         {answer, if(device?, do: [{topic, message, publisher} | devices], else: devices)}}
      end)
    end

    def emptied do
      Agent.get(__MODULE__, fn {_answer, devices} ->
        for {topic, "", publisher} <- devices, do: {topic, publisher}
      end)
    end

    def discovered do
      Agent.get(__MODULE__, fn {_answer, devices} ->
        for {topic, message, _publisher} <- devices, message != "", do: {topic, message}
      end)
    end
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

    opts =
      publishing_options(settings) ++
        [name: __MODULE__, deps_vehicles: {VehiclesMock, @vehicles}, deps_publisher: Broker]

    pubsub = start_supervised!({PubSub, opts})
    at_start = published(pubsub)

    if settings[:discovery] && length(Log.list_cars()) > length(logged), do: wait_until_emptied()

    result = %{at_start: at_start, emptied: topics(Broker.emptied())}

    result =
      if settings[:discovery] && !refused?,
        do: Map.put(result, :discovered, discover(pubsub)),
        else: result

    if added, do: Map.put(result, :later, add(added, logged, pubsub)), else: result
  end

  # The device configs of cars without a logger are emptied in a task of its own.
  defp wait_until_emptied(attempts \\ 500)
  defp wait_until_emptied(0), do: raise("no device config is emptied")

  defp wait_until_emptied(attempts) do
    case Broker.emptied() do
      [] ->
        Process.sleep(2)
        wait_until_emptied(attempts - 1)

      [{_topic, task} | _others] ->
        ref = Process.monitor(task)

        receive do
          {:DOWN, ^ref, :process, ^task, _reason} -> :ok
        after
          1_000 -> raise "the device configs are not all emptied"
        end
    end
  end

  # Those TeslaMate starts the publishing with.
  defp publishing_options(settings) do
    {:ok, {_flags, children}} = Mqtt.init([host: "broker"] ++ settings)

    Enum.find_value(children, fn
      %{id: PubSub, start: {PubSub, :start_link, [opts]}} -> opts
      _other -> nil
    end)
  end

  defp add(added, logged, pubsub) do
    :ok = VehiclesMock.set_summaries(@vehicles, Enum.map(logged ++ added, &summary/1))
    send(pubsub, {Vehicles, :vehicles_changed})
    published(pubsub)
  end

  defp summary(label), do: %Summary{car: label |> Database.id!() |> Log.get_car!()}

  defp published(pubsub) do
    pubsub
    |> subscribers()
    |> Enum.map(fn {car_id, pid, _type, _modules} ->
      # The subscriber cleans up on start.
      :sys.get_state(pid)
      Database.label("cars", car_id)
    end)
    |> Enum.sort()
  end

  defp subscribers(pubsub) do
    pubsub |> :sys.get_state() |> Map.fetch!(:supervisor) |> Supervisor.which_children()
  end

  # Without the second that Home Assistant gets to remove the devices of older
  # versions.
  defp discover(pubsub) do
    with_mock Process, [:passthrough], sleep: fn _ms -> :ok end do
      for {car_id, pid, _type, _modules} <- subscribers(pubsub) do
        send(pid, %{summary(Database.label("cars", car_id)) | healthy: true})
        :sys.get_state(pid)
      end
    end

    Map.new(Broker.discovered(), fn {topic, message} ->
      {label(topic), Jason.decode!(message)["device"]["configuration_url"]}
    end)
  end

  # The id in a topic is the one of the case, negative and without a meaning.
  defp topics(devices) do
    devices
    |> Enum.map(fn {topic, _publisher} -> label(topic) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp label(topic) do
    Regex.replace(~r/-\d+/, topic, &Database.label("cars", String.to_integer(&1)))
  end
end
