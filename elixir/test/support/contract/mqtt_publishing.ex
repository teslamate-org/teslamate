defmodule TeslaMate.Contract.MqttPublishing do
  @moduledoc """
  What is published of a car while the broker refuses some of it. The values
  and their topics are the subject of the characterization goldens.

  `given`: `settings`, those of the configuration that change the topics
  (`namespace`, `discovery`, `discovery_prefix`, `discovery_base_url`);
  `refused`, by topic how often the broker refuses it; `steps`, one after the
  other:

    * `{"show": {...}}` — the car shows these values; `null` is an observed one.
      With `no_answer`, a topic, the broker does not answer to its value: the step
      ends when TeslaMate stops waiting, after `waited_s`
    * `"retry"` — the time until the next try of the discovery is over;
      `"retry_too_late"`: it was over at the moment the discovery succeeded

  `car` among the values is the car as stored, with its `name`.

  The car has the id 1. The result lists what was published on start and at
  each step: `values`, `<topic> = <value>`, marked `(not retained)` if the
  broker does not keep it; `discovery`, the topics of the device configs with
  the name, the model and the software version of the device; and
  `cleared`, the number of other discovery topics that were emptied. `paused_s`
  is the time TeslaMate gives Home Assistant to process the emptied topics before
  the discovery is published, and `retry` the seconds until the discovery is tried
  again.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import Mock

  alias TeslaMate.Contract
  alias TeslaMate.Contract.Timers
  alias TeslaMate.Log.Car
  alias TeslaMate.Mqtt.PubSub.VehicleSubscriber
  alias TeslaMate.Vehicles.Vehicle.Summary

  @publisher Module.concat(__MODULE__, Publisher)
  @vehicles Module.concat(__MODULE__, Vehicles)

  @impl true
  def run(given) do
    [settings, refused, steps] = Contract.take!(given, ["settings", "refused", "steps"])

    responses =
      Map.new(refused, fn {topic, times} ->
        {topic, List.duplicate({:error, :disconnected}, times)}
      end)

    start_supervised!({MqttPublisherMock, name: @publisher, pid: self(), responses: responses})
    start_supervised!({VehiclesMock, name: @vehicles, pid: self()})

    subscriber =
      start_supervised!(
        {VehicleSubscriber,
         Enum.map(settings, fn {key, value} -> {String.to_atom(key), value} end) ++
           [
             car_id: 1,
             deps_publisher: {MqttPublisherMock, @publisher},
             deps_vehicles: {VehiclesMock, @vehicles}
           ]}
      )

    test = self()
    start = published(subscriber)

    pause = fn ms ->
      send(test, {:sleeps, ms})
      :ok
    end

    with_mock Process, [:passthrough], sleep: pause do
      %{start: start, steps: Enum.map(steps, &step(&1, subscriber))}
    end
  end

  defp step(%{"show" => values, "no_answer" => topic}, subscriber) do
    MqttPublisherMock.ignore_next(@publisher, topic)

    waited_ms =
      Timers.record(subscriber, fn set_timers ->
        send(subscriber, summary(values))
        wait_until(fn -> MqttPublisherMock.unanswered(@publisher) == 1 end)
        # One process sets a time limit for each value and watches those that
        # are being published, besides the subscriber itself.
        [{watcher, %{ms: ms}} | _] = limits = set_timers.()
        wait_until(fn -> length(Process.info(watcher, :monitors) |> elem(1)) == 2 end)
        for {^watcher, %{ms: ^ms, message: message}} <- limits, do: send(watcher, message)
        :sys.get_state(subscriber)
        ms
      end)

    subscriber |> published() |> Map.put(:waited_s, waited_ms / 1000)
  end

  defp step(%{"show" => values}, subscriber) do
    send(subscriber, summary(values))
    published(subscriber)
  end

  defp step("retry", subscriber) do
    send(subscriber, {:retry_discovery, :sys.get_state(subscriber).discovery_retry_token})
    published(subscriber)
  end

  defp step("retry_too_late", subscriber) do
    send(subscriber, {:retry_discovery, make_ref()})
    published(subscriber)
  end

  defp wait_until(reached?, attempts \\ 500)
  defp wait_until(_reached?, 0), do: raise("the value is not published")

  defp wait_until(reached?, attempts) do
    unless reached?.() do
      :timer.sleep(2)
      wait_until(reached?, attempts - 1)
    end
  end

  defp summary(%{"car" => %{"name" => name}} = values),
    do: %{summary(Map.delete(values, "car")) | car: %Car{name: name}}

  defp summary(values) do
    values = Map.new(values, fn {key, value} -> {String.to_atom(key), value} end)
    observed_nil = for {key, nil} <- values, do: key
    struct!(%Summary{healthy: true, observed_nil: observed_nil}, values)
  end

  defp published(subscriber) do
    %{discovery_retry_delay: retry} = :sys.get_state(subscriber)
    {discovery, values} = Enum.split_with(messages(), fn {topic, _, _} -> discovery?(topic) end)
    Enum.each(discovery, &retained!/1)

    %{
      values: values |> Enum.map(&value/1) |> Enum.sort(),
      discovery:
        for({topic, message, _opts} <- discovery, message != "", do: device(topic, message)),
      cleared: Enum.count(discovery, fn {_topic, message, _opts} -> message == "" end),
      paused_s: paused_s(),
      retry: retry && div(retry, 1000)
    }
    |> Map.reject(fn {_key, value} -> value in [nil, [], 0] end)
  end

  defp paused_s do
    receive do
      {:sleeps, ms} -> ms / 1000
    after
      0 -> nil
    end
  end

  defp device(topic, message) do
    device = Jason.decode!(message)["device"]
    "#{topic}: #{device["name"]}, #{device["model"]}, #{device["sw_version"]}"
  end

  defp discovery?(topic), do: not String.starts_with?(topic, "teslamate/")

  # A device config stays with the broker, and so does its removal.
  defp retained!({_topic, _message, opts} = message) do
    %{retain: true, qos: 1} = Map.new(opts)
    message
  end

  # Published by tasks the subscriber has awaited, so all are in the mailbox.
  defp messages do
    receive do
      {MqttPublisherMock, {:publish, topic, message, opts}} ->
        [{topic, message, opts} | messages()]
    after
      0 -> []
    end
  end

  defp value({topic, message, opts}) do
    %{retain: retain, qos: 1} = Map.new(opts)
    "#{topic} = #{message}" <> if(retain, do: "", else: " (not retained)")
  end
end
