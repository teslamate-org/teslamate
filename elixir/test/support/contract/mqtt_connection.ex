defmodule TeslaMate.Contract.MqttConnection do
  @moduledoc """
  The connection to the MQTT broker, as the broker sees it: the case runs
  against a broker that listens on this machine and decodes every packet.

  `given`: `settings`, those of the configuration that concern the connection
  (`username`, `password`, `tls`, `accept_invalid_certs`, `ipv6`, `host`,
  `port`), and either

    * `server: true` — asks only for the server TeslaMate connects to, or
    * `publish`, messages that are published one after the other: `topic`,
      `payload`, `qos`, `retain` and `timeout_ms`. `broker` says what the broker
      does with one that asks for an acknowledgement: `"acknowledge"` (the
      default), `"acknowledge_late"`, only when the next one comes, or
      `"ignore"`; or that it is `"unreachable"`, or that it `"restarts"`, which
      ends the connection, or `"breaks_the_protocol"` after the first message; or
      `"none"`: the MQTT client is not running, as while it is started again.

  The result is the `server`, or the `connect` packet, the `packets` that
  followed and the `outcomes` of publishing. The client id is random: the
  result has its prefix. If the broker restarts, `connects_again` is the packet
  that follows. `gives_up_after_s` lists how long TeslaMate waits for an
  acknowledgement, if a message sets no `timeout_ms`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Assertions, only: [assert_receive: 2]
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Mqtt}
  alias TeslaMate.Contract.Timers
  alias TeslaMate.Mqtt.Publisher
  alias Tortoise311.Package

  @receive_ms 5_000

  defmodule Broker do
    @moduledoc "Accepts one connection and reports the packets it gets."

    alias Tortoise311.Package

    def child_spec({listener, behaviour, parent}) do
      Supervisor.child_spec({Task, fn -> accept(listener, behaviour, parent) end}, id: __MODULE__)
    end

    defp accept(listener, behaviour, parent) do
      {:ok, socket} = :gen_tcp.accept(listener)
      serve(socket, behaviour, parent)
      accept(listener, "acknowledge", parent)
    end

    defp serve(socket, behaviour, parent) do
      case packet(socket) do
        {:ok, %Package.Publish{} = packet} when behaviour == "restarts" ->
          send(parent, {:packet, packet})
          :gen_tcp.close(socket)

        {:ok, %Package.Publish{} = packet} when behaviour == "breaks_the_protocol" ->
          send(parent, {:packet, packet})
          # Only a client may ask for a ping.
          reply(socket, %Package.Pingreq{})
          serve(socket, "acknowledge", parent)

        {:ok, packet} ->
          answer(packet, socket, behaviour)
          send(parent, {:packet, packet})
          serve(socket, behaviour, parent)

        {:error, :closed} ->
          :ok
      end
    end

    defp answer(%Package.Connect{}, socket, _behaviour),
      do: reply(socket, %Package.Connack{session_present: false, status: :accepted})

    defp answer(%Package.Publish{qos: 1, identifier: id}, socket, "acknowledge"),
      do: reply(socket, %Package.Puback{identifier: id})

    defp answer(%Package.Publish{qos: 1, identifier: id}, socket, "acknowledge_late") do
      if late = Process.put(:late, id), do: reply(socket, %Package.Puback{identifier: late})
    end

    defp answer(_packet, _socket, _behaviour), do: :ok

    defp reply(socket, packet), do: :ok = :gen_tcp.send(socket, Package.encode(packet))

    # The fixed header: a byte, then the length, 7 bits a byte, the lowest first.
    defp packet(socket) do
      with {:ok, <<type>>} <- :gen_tcp.recv(socket, 1),
           {:ok, length_bytes, length} <- length(socket, <<>>, 0, 1),
           {:ok, body} <- body(socket, length) do
        {:ok, Package.decode(<<type, length_bytes::binary, body::binary>>)}
      end
    end

    defp length(socket, bytes, sum, factor) do
      with {:ok, <<more::1, value::7>> = byte} <- :gen_tcp.recv(socket, 1) do
        sum = sum + value * factor
        bytes = bytes <> byte
        if more == 1, do: length(socket, bytes, sum, factor * 128), else: {:ok, bytes, sum}
      end
    end

    defp body(_socket, 0), do: {:ok, <<>>}
    defp body(socket, length), do: :gen_tcp.recv(socket, length)
  end

  @impl true
  def run(given) do
    [settings, server?, publish, broker] =
      Contract.take!(given, ["settings"], ["server", "publish", "broker"])

    settings = Enum.map(settings, fn {key, value} -> {String.to_atom(key), value} end)

    cond do
      server? -> server(settings)
      broker == "none" -> %{outcomes: Enum.map(publish, &(&1 |> publish_one() |> outcome()))}
      broker == "unreachable" -> publish_nowhere(settings, publish)
      true -> publish(settings, publish, broker || "acknowledge")
    end
  end

  defp server(settings) do
    {transport, opts} = settings |> connection() |> Keyword.fetch!(:server)

    %{
      host: opts[:host],
      port: opts[:port],
      tls:
        if(transport == Tortoise311.Transport.SSL, do: %{verify: opts[:verify] == :verify_peer}),
      ipv6: :inet6 in opts[:opts]
    }
  end

  defp publish(settings, messages, broker) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    start_supervised!({Broker, {listener, broker, self()}})

    client_id = connect(settings, port)
    connect = receive_packet()
    wait_until_connected(client_id)

    controller = client_id |> controller() |> Process.monitor()
    ends? = broker in ["restarts", "breaks_the_protocol"]
    {sent, again} = if ends?, do: Enum.split(messages, 1), else: {messages, []}
    result = publish_all(sent, broker)

    result =
      case broker do
        "restarts" ->
          connects_again = receive_packet()
          wait_until_connected(client_id)

          result
          |> add(publish_all(again, broker))
          |> Map.put(:connects_again, packet(connects_again))

        "breaks_the_protocol" ->
          assert_receive {:DOWN, ^controller, :process, _pid, _reason}, @receive_ms
          wait_until(fn -> controller(client_id) end)
          add(result, publish_all(again, broker))

        _other ->
          result
      end

    Map.put(result, :connect, packet(connect))
  end

  defp add(result, later), do: Map.merge(result, later, fn _key, a, b -> a ++ b end)

  # The part of the client that judges what the broker sends.
  defp controller(client_id) do
    Tortoise311.Connection.Controller
    |> Tortoise311.Registry.via_name(client_id)
    |> GenServer.whereis()
  end

  defp wait_until(reached?, attempts \\ 500)
  defp wait_until(_reached?, 0), do: raise("the MQTT client does not come back")

  defp wait_until(reached?, attempts) do
    unless reached?.() do
      Process.sleep(2)
      wait_until(reached?, attempts - 1)
    end
  end

  defp publish_nowhere(settings, messages) do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)
    connect(settings, port)
    %{outcomes: Enum.map(messages, &(&1 |> publish_one() |> outcome()))}
  end

  defp connect(settings, port) do
    connection = connection([host: "127.0.0.1", port: port] ++ settings)
    client_id = Keyword.fetch!(connection, :client_id)
    {:ok, _pid} = Tortoise311.Events.register(client_id, :status)
    # The client waits a second before it connects for the first time.
    start_supervised!({Tortoise311.Connection, [first_connect_delay: 0] ++ connection})
    start_supervised!({Publisher, client_id: client_id})
    client_id
  end

  # Every part of the client has heard of it, too: they registered before.
  defp wait_until_connected(client_id) do
    receive do
      {{Tortoise311, ^client_id}, :status, :up} -> :ok
    after
      @receive_ms -> raise "TeslaMate does not connect"
    end

    for part <- [Tortoise311.Connection.Inflight, Tortoise311.Connection.Controller] do
      :sys.get_state(Tortoise311.Registry.via_name(part, client_id))
    end
  end

  defp publish_all(messages, broker) do
    {outcomes, waited} =
      messages
      |> Enum.map(fn message ->
        if broker == "ignore" and message["qos"] == 1 and not is_map_key(message, "timeout_ms"),
          do: give_up(message),
          else: {publish_one(message), nil}
      end)
      |> Enum.unzip()

    result = %{
      packets: Enum.map(messages, &received/1),
      outcomes: Enum.map(outcomes, &outcome/1)
    }

    case Enum.reject(waited, &is_nil/1) do
      [] -> result
      waited -> Map.put(result, :gives_up_after_s, waited)
    end
  end

  # Ends the time limit at once.
  defp give_up(message) do
    publisher = Process.whereis(Publisher)

    Timers.record(publisher, fn set_timers ->
      publishing = Task.async(fn -> publish_one(message) end)
      {limit, %{ms: ms}} = await_limit(publisher, set_timers)
      send(publisher, limit)
      {Task.await(publishing), ms / 1000}
    end)
  end

  defp await_limit(publisher, set_timers) do
    limits =
      for {^publisher, %{message: {:publish_timeout, _ref} = limit} = timer} <- set_timers.(),
          do: {limit, timer}

    case limits do
      [limit] ->
        limit

      [] ->
        Process.sleep(2)
        await_limit(publisher, set_timers)
    end
  end

  defp publish_one(%{"topic" => topic, "payload" => payload} = message) do
    opts =
      for {key, option} <- [{"qos", :qos}, {"retain", :retain}, {"timeout_ms", :timeout}],
          Map.has_key?(message, key),
          do: {option, message[key]}

    Publisher.publish(topic, payload, opts)
  end

  # Refused before anything is sent.
  defp received(%{"qos" => qos}) when qos not in 0..2, do: nil
  defp received(_message), do: packet(receive_packet())

  defp receive_packet do
    receive do
      {:packet, packet} -> packet
    after
      @receive_ms -> raise "the broker got no packet"
    end
  end

  # The child TeslaMate supervises, so that its settings are the ones tested.
  defp connection(settings) do
    {:ok, {_flags, children}} = Mqtt.init(settings)

    Enum.find_value(children, fn
      %{id: Tortoise311.Connection, start: {_module, :start_link, [connection | _]}} -> connection
      _other -> nil
    end) || raise "TeslaMate starts no MQTT connection: #{inspect(children)}"
  end

  defp packet(%Package.Connect{} = connect) do
    %{
      protocol: "#{connect.protocol} #{connect.protocol_version}",
      client_id_prefix: String.slice(connect.client_id, 0, 10),
      username: connect.user_name,
      password: connect.password,
      clean_session: connect.clean_session,
      keep_alive_s: connect.keep_alive,
      will: connect.will
    }
  end

  defp packet(%Package.Publish{} = publish) do
    %{topic: publish.topic, payload: publish.payload, qos: publish.qos, retain: publish.retain}
  end

  defp outcome(:ok), do: "ok"
  defp outcome({:error, reason}) when is_atom(reason), do: %{error: reason}
  defp outcome({:error, {reason, value}}), do: %{error: reason, value: value}
end
