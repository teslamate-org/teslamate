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
      default) or `"ignore"`.

  The result is the `server`, or the `connect` packet, the `packets` that
  followed and the `outcomes` of publishing. The client id is random: the
  result has its prefix.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Mqtt}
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
    end

    defp serve(socket, behaviour, parent) do
      case packet(socket) do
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

    if server?, do: server(settings), else: publish(settings, publish, broker || "acknowledge")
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

    connection = connection([host: "127.0.0.1", port: port] ++ settings)
    client_id = Keyword.fetch!(connection, :client_id)
    start_supervised!({Tortoise311.Connection, connection})
    start_supervised!({Publisher, client_id: client_id})

    connect = receive_packet()
    {:ok, _connection} = Tortoise311.Connection.connection(client_id, timeout: @receive_ms)
    outcomes = Enum.map(messages, &(&1 |> publish_one() |> outcome()))

    %{connect: packet(connect), packets: Enum.map(messages, &received/1), outcomes: outcomes}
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
