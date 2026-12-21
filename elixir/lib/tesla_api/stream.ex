defmodule TeslaApi.Stream do
  use WebSockex

  require Logger
  alias TeslaApi.Auth
  alias TeslaApi.Middleware.FleetAuth
  alias __MODULE__.Data

  defmodule State do
    defstruct auth: nil,
              vehicle_id: nil,
              timer: nil,
              replace_timer: nil,
              receiver: &IO.inspect/1,
              last_data: nil,
              timeouts: 0,
              disconnects: 0,
              garbled: 0
  end

  @columns ~w(speed odometer soc elevation est_heading est_lat est_lng power shift_state range
              est_range heading)a

  @shift_states ~w(P D N R)

  @cacerts CAStore.file_path()
           |> File.read!()
           |> :public_key.pem_decode()
           |> Enum.map(fn {_, cert, _} -> cert end)

  def start_link(args) do
    state = %State{
      receiver: Keyword.get(args, :receiver, &Logger.debug(inspect(&1))),
      vehicle_id: Keyword.fetch!(args, :vehicle_id),
      auth: Keyword.fetch!(args, :auth)
    }

    endpoint_url =
      case Auth.region(state.auth) do
        :chinese ->
          System.get_env("TESLA_WSS_HOST", "wss://streaming.vn.cloud.tesla.cn") <> "/streaming/"

        _global ->
          System.get_env("TESLA_WSS_HOST", "wss://streaming.vn.teslamotors.com") <> "/streaming/"
      end

    WebSockex.start_link(endpoint_url, __MODULE__, state,
      socket_connect_timeout: :timer.seconds(15),
      socket_recv_timeout: :timer.seconds(30),
      name: :"stream_#{state.vehicle_id}",
      cacerts: @cacerts,
      insecure: System.get_env("TESLA_WSS_TLS_ACCEPT_INVALID_CERTS", "") == "true",
      async: true
    )
  end

  @doc """
  Decodes the comma-separated `value` of a `data:update` frame into `Data`.
  The column order is the one this client subscribes with.
  """
  def decode_frame!(value) when is_binary(value) do
    Enum.zip([:time | @columns], String.split(value, ","))
    |> Enum.into(%{})
    |> Data.into!()
  end

  def disconnect(pid) do
    WebSockex.cast(pid, :disconnect)
  end

  @impl true
  def handle_cast(:disconnect, %State{vehicle_id: vid} = state) do
    send(self(), :exit)
    {:reply, frame!(%{msg_type: "data:unsubscribe", tag: "#{vid}"}), state}
  end

  # A connection ends a connection failure; what the server delivers on it
  # is still to be seen.
  @impl true
  def handle_connect(_conn, state) do
    Logger.debug("Connection established")
    state.receiver.(:connected)
    send(self(), :subscribe)
    {:ok, state}
  end

  @impl true
  def handle_info(:subscribe, %State{auth: %Auth{token: access_token}, vehicle_id: vid} = state) do
    Logger.debug("Subscribing …")

    cancel_timer(state.timer)
    ms = replace_after_ms(state.timeouts)
    timer = Process.send_after(self(), :timeout, ms)

    connect_message = %{
      msg_type: "data:subscribe_oauth",
      token: FleetAuth.token() || access_token,
      value: Enum.join(@columns, ","),
      tag: "#{vid}"
    }

    {:reply, frame!(connect_message), %State{state | timer: timer}}
  end

  def handle_info(:timeout, %State{timeouts: t, receiver: receiver} = state) do
    Logger.debug("Stream.Timeout / #{inspect(t)}")

    if match?(%State{last_data: %Data{}}, state) and rem(t, 10) == 4 do
      receiver.(:inactive)
    end

    {:close, %State{state | timeouts: t + 1}}
  end

  # The connection sent garbled data and no valid frame since: the stream is
  # blind until a valid frame arrives on a new one.
  def handle_info({:timeout, ref, :replace}, %State{replace_timer: ref, garbled: g} = state) do
    cancel_timer(state.timer)
    state.receiver.({:blind, :garbled})

    {:close, %State{state | garbled: g + 1}}
  end

  # A replacement that was cancelled after it had fired already
  def handle_info({:timeout, _ref, :replace}, state) do
    {:ok, state}
  end

  def handle_info({:ssl, _, _} = msg, state) do
    Logger.warning("Received unexpected message: #{inspect(msg)}")
    {:ok, state}
  end

  def handle_info(:exit, _state) do
    exit(:normal)
  end

  @impl true
  def handle_frame({_type, msg}, %State{vehicle_id: vid} = state) do
    tag = to_string(vid)

    cancel_timer(state.timer)
    timer = Process.send_after(self(), :timeout, :timer.seconds(30))
    state = %State{state | timer: timer}

    case Jason.decode(msg) do
      {:ok, %{"msg_type" => "control:hello", "connection_timeout" => t}} ->
        Logger.debug("control:hello – #{t}")
        {:ok, state}

      {:ok, %{"msg_type" => "data:update", "tag" => ^tag, "value" => value}}
      when is_binary(value) ->
        data = decode_frame!(value)

        if valid?(data) do
          state.receiver.(data)
          cancel_timer(state.replace_timer)

          {:ok,
           %State{
             state
             | last_data: data,
               timeouts: 0,
               disconnects: 0,
               garbled: 0,
               replace_timer: nil
           }}
        else
          Logger.debug(
            "Ignored garbled data from Tesla's stream (values in the wrong fields) – #{value}"
          )

          {:ok, schedule_replace(state)}
        end

      {:ok, %{"msg_type" => "data:error", "tag" => ^tag, "error_type" => "vehicle_disconnected"}} ->
        # resubscribing is up to the backoff below
        cancel_timer(state.replace_timer)
        state = %State{state | replace_timer: nil}

        case state.disconnects do
          d when d != 0 and rem(d, 10) == 0 ->
            Logger.warning("Too many disconnects from streaming API")

            cancel_timer(state.timer)
            state.receiver.(:too_many_disconnects)

            {:ok, %State{state | disconnects: d + 1}}

          d ->
            ms =
              case state do
                %State{last_data: %Data{shift_state: s}} when s in @shift_states ->
                  exp_backoff_ms(d, base: 1.3, max_seconds: 8)

                %State{} ->
                  exp_backoff_ms(d, min_seconds: 15, max_seconds: 30)
              end

            cancel_timer(state.timer)
            timer = Process.send_after(self(), :subscribe, ms)

            {:ok, %State{state | timer: timer, disconnects: d + 1}}
        end

      {:ok,
       %{"msg_type" => "data:error", "tag" => ^tag, "error_type" => "vehicle_error", "value" => v}} ->
        case v do
          "Vehicle is offline" ->
            Logger.info("Streaming API: Vehicle offline")
            state.receiver.(:vehicle_offline)

          _ ->
            Logger.error("Vehicle Error: #{v}")
        end

        {:ok, state}

      {:ok, %{"msg_type" => "data:error", "tag" => ^tag, "error_type" => "client_error"} = msg} ->
        case msg do
          %{"value" => "owner_api error:" <> _ = error} ->
            Logger.warning("Streaming API Client Error: #{error}")
            {:close, state}

          %{"value" => "Can't validate token" <> _} ->
            Logger.warning("Streaming API: Tokens expired")
            state.receiver.(:tokens_expired)
            {:ok, state}

          _ ->
            raise "Client Error: #{inspect(msg)}"
        end

      {:ok, %{"msg_type" => "data:error", "tag" => ^tag, "error_type" => type, "value" => v}} ->
        Logger.error("Error #{inspect(type)}: #{v}")
        {:ok, state}

      {:ok, msg} ->
        Logger.warning("Unknown Message: #{inspect(msg, pretty: true)}")
        {:ok, state}

      {:error, reason} ->
        Logger.error("Invalid data frame: #{inspect(reason)}")
        {:ok, state}
    end
  end

  @impl true
  def handle_disconnect(%{reason: reason, attempt_number: n}, %State{} = state)
      when is_number(n) do
    cancel_timer(state.timer)
    cancel_timer(state.replace_timer)
    state = %State{state | replace_timer: nil}

    # Only a connection closed here to replace it was no failure; until the
    # next connection is made, the stream is blind.
    unless match?({:local, :normal}, reason), do: state.receiver.({:blind, :connection})

    case reason do
      {:local, :normal} ->
        Logger.debug(
          "Connection was closed (a:#{n}|t:#{state.timeouts}|d:#{state.disconnects}|g:#{state.garbled}). Reconnecting …"
        )

        {:reconnect, state}

      {:remote, :closed} ->
        Logger.warning("WebSocket disconnected. Reconnecting …")

        n
        |> exp_backoff_ms(max_seconds: 10)
        |> Process.sleep()

        {:reconnect, %{state | last_data: nil}}

      %WebSockex.ConnError{} = e ->
        Logger.warning("Disconnected! #{Exception.message(e)} | #{n}")

        n
        |> exp_backoff_ms(min_seconds: 1)
        |> Process.sleep()

        {:reconnect, state}

      %WebSockex.RequestError{} = e ->
        Logger.warning("Disconnected! #{Exception.message(e)} | #{n}")

        n
        |> exp_backoff_ms(min_seconds: 1)
        |> Process.sleep()

        {:reconnect, state}
    end
  end

  @impl true
  def terminate(:normal, _state), do: :ok

  def terminate(reason, _state) do
    # https://github.com/Azolo/websockex/issues/51
    with {exception, stacktrace} <- reason, true <- is_exception(exception) do
      Logger.error(fn -> Exception.format(:error, exception, stacktrace) end)
    else
      _ -> Logger.error("Terminating: #{inspect(reason)}")
    end

    :ok
  end

  ## Private

  defp frame!(data) when is_map(data), do: {:text, Jason.encode!(data)}

  # The stream server intermittently sends frames with our tag in another
  # column layout than the one subscribed with. Such a frame is recognised by
  # values that no column of ours can hold: a shift state other than P, D, N
  # or R, or a coordinate out of range. It is dropped; like any frame, it
  # resets the timeout.
  defp valid?(%Data{shift_state: s, est_lat: lat, est_lng: lng}) do
    (is_nil(s) or s in @shift_states) and within?(lat, 90) and within?(lng, 180)
  end

  defp within?(nil, _max), do: true
  defp within?(value, max), do: abs(value) <= max

  # Such a layout can last for the whole connection, and a new connection may
  # bring back the subscribed one. The first garbled frame on a connection
  # schedules its replacement; later ones leave that schedule as it is, so
  # that frames arriving several times per second cannot postpone or repeat
  # it. The delay grows with every replacement in a row, and a valid frame
  # cancels a scheduled replacement and resets the delay.
  defp schedule_replace(%State{replace_timer: nil, garbled: g} = state) do
    %State{state | replace_timer: :erlang.start_timer(replace_after_ms(g), self(), :replace)}
  end

  defp schedule_replace(%State{} = state), do: state

  # How long the n-th connection in a row without valid data is kept before it
  # is replaced, whether it stays silent or sends garbled data: both open
  # connections to Tesla's server no more often than this.
  defp replace_after_ms(n), do: exp_backoff_ms(n, min_seconds: 10, max_seconds: 30)

  defp exp_backoff_ms(n, opts) when is_number(n) and 0 <= n do
    base = Keyword.get(opts, :base, 2)
    min = Keyword.get(opts, :min_seconds, 0)
    max = Keyword.get(opts, :max_seconds, 30)

    :math.pow(base, n) |> min(max) |> max(min) |> round() |> :timer.seconds()
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref) when is_reference(ref), do: Process.cancel_timer(ref)
end
