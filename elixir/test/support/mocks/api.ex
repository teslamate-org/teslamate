defmodule ApiMock do
  use GenServer

  alias TeslaMate.Characterization.Clock
  alias TeslaMate.Vehicles.Vehicle

  defmodule State do
    defstruct [
      :pid,
      :events,
      :pending_vehicle_data,
      :receiver,
      :vid,
      :vehicle,
      :last_served,
      :stub,
      :stub_ref,
      :held_sign_in,
      :pause,
      sign_in: :ok,
      expect_restart: false,
      calls: [],
      interactions: [],
      polls: []
    ]
  end

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  end

  def get_vehicle(name, id), do: GenServer.call(name, {:fetch, :get_vehicle, id})

  def get_vehicle_with_state(name, id),
    do: GenServer.call(name, {:fetch, :get_vehicle_with_state, id})

  def stream(name, vid, receiver), do: GenServer.call(name, {:stream, vid, receiver})

  def sign_in(name, tokens), do: GenServer.call(name, {:sign_in, tokens})

  # Replies of delivered user-action calls, in delivery order — the outer
  # behaviour of the action (what the UI would get back), captured by the
  # characterization harness.
  def calls(name), do: GenServer.call(name, :calls)

  # Interactions with neighbouring systems that leave neither a row nor a
  # topic — stream connect/disconnect, the supervisor kill — each tagged
  # with the index of the API event served last (see :indexed events).
  def interactions(name), do: GenServer.call(name, :interactions)
  def record_interaction(name, interaction), do: GenServer.call(name, {:record, interaction})

  # The polls of a characterization replay in order: the interval the vehicle
  # set before each, what it asked for, and the index of the API event it was
  # served last.
  def polls(name), do: GenServer.call(name, :polls)

  # Callbacks

  @impl true
  def init(opts) do
    state = %State{
      pid: Keyword.fetch!(opts, :pid),
      events: Keyword.get(opts, :events, []),
      vehicle: Keyword.get(opts, :vehicle),
      sign_in: Keyword.get(opts, :sign_in, :ok),
      expect_restart: Keyword.get(opts, :expect_restart, false)
    }

    {:ok, state}
  end

  # The arrival of a fetch call, before the deliveries at its serve boundary:
  # the interval is still the one that led to it. A fetch can ask twice, from
  # one process. Until it is answered, the vehicle's timers are held: the answer
  # comes before the poll a delivery schedules.
  @impl true
  def handle_call({:fetch, action, id}, from, %State{vehicle: nil} = state),
    do: handle_call({action, id}, from, state)

  def handle_call({:fetch, _action, _id}, {pid, _tag}, %State{pause: %Task{}} = state),
    do: raise_no_pause(state, pid)

  def handle_call(
        {:fetch, _action, _id},
        {pid, _tag},
        %State{pending_vehicle_data: {_, _}, polls: [%{pid: poller} | _]}
      )
      when pid != poller do
    raise "the poll before asked only for the state, but its snapshot carries data — declare " <>
            "the state alone, and the data as the answer to the poll that asks for it"
  end

  def handle_call({:fetch, action, id}, {pid, _tag} = from, %State{polls: polls} = state) do
    :ok = Clock.hold_timers()

    polls =
      case polls do
        [%{pid: ^pid} = poll | before] ->
          [%{poll | asks: poll.asks ++ [action]} | before]

        polls ->
          interval = Clock.take_interval()
          [%{pid: pid, interval: interval, asks: [action], served: nil} | polls]
      end

    case handle_call({action, id}, from, %State{state | polls: polls}) do
      {:reply, result, state} ->
        {:reply, answer(action, result), await_pause(state, pid)}

      {:noreply, state} ->
        :ok = Clock.release_timers()
        {:noreply, state}
    end
  end

  def handle_call(
        {:get_vehicle_with_state, id},
        _from,
        %State{pending_vehicle_data: {id, result}} = state
      ) do
    {:reply, result, advance_event(state)}
  end

  # A stream event at the queue head is delivered at the serve boundary:
  # the fetch task is parked in this call while the vehicle is free, so the
  # get_state round trip proves the frame is processed before the API event
  # is served — deterministic interleaving without a wall-clock wait. The
  # delivery runs through a proxy task like a call (deliver_stream/2): the
  # reconnecting stream controls call back into this mock synchronously.
  def handle_call(
        {action, id},
        from,
        %State{events: [{:stream_delivery, payload} | events]} = state
      )
      when action in [:get_vehicle, :get_vehicle_with_state] do
    case deliver_stream(payload, %State{state | events: events}) do
      {:continue, state} ->
        handle_call({action, id}, from, state)

      {:down, state} ->
        # The parked fetch task went down with the vehicle: nobody reads a
        # reply, and the next API event is the restarted vehicle's.
        {:noreply, state}
    end
  end

  # A clock event advances the replay's clock at the serve boundary, before
  # the next API event is served — the vehicle reads the new time when it
  # processes that event.
  def handle_call({action, id}, from, %State{events: [{:clock_delivery, set} | events]} = state)
      when action in [:get_vehicle, :get_vehicle_with_state] do
    :ok = set.()
    handle_call({action, id}, from, %State{state | events: events})
  end

  # A repair (the Terrain pass that adds the missing elevation, or a manual
  # fix such as closing a drive by hand) runs at the serve boundary through a
  # proxy task, so a repair that never completes raises with a named timeout;
  # it returns once the repair is over. The vehicle takes no part in it and
  # sends no fetch call meanwhile: the parked poll is its one fetch in
  # flight. A call breaking this invariant would stay in the mailbox
  # (:ignore_fetch) until the parked caller has been served.
  def handle_call(
        {action, id},
        from,
        %State{events: [{:repair_delivery, repair} | events]} = state
      )
      when action in [:get_vehicle, :get_vehicle_with_state] do
    proxy = Task.async(repair)

    {:continue, state} =
      await_proxy(proxy, "repair", %State{state | events: events}, nil, :ignore_fetch, fn
        :ok, state, _last -> {:continue, state}
      end)

    handle_call({action, id}, from, state)
  end

  # A declared user-action call (e.g. suspend_logging) is delivered at the
  # serve boundary through a proxy task: the vehicle's suspend handler calls
  # back into this mock synchronously (fetch_strict), so a blocking call from
  # here would deadlock. The selective receive answers that strict fetch from
  # the queue through the same exec path as any serve, then the proxy's reply
  # is the proof the call handler completed.
  def handle_call({action, id}, from, %State{events: [{:call_delivery, call} | events]} = state)
      when action in [:get_vehicle, :get_vehicle_with_state] do
    {call, doomed_result} =
      case call do
        {:suspend_logging, {:error, _reason} = error} -> {:suspend_logging, error}
        call -> {call, nil}
      end

    case deliver_call(call, %State{state | events: events}) do
      {:suspended, last_result, state} ->
        # The caller's fetch task is doomed: the vehicle reset its task on
        # suspending and will discard this reply by reference. Serve the error
        # the scenario declares for it, or the last payload again, instead of
        # consuming a scenario event for a reply nobody reads.
        {:reply, doomed_result || last_result, state}

      {:continue, state} ->
        handle_call({action, id}, from, state)
    end
  end

  def handle_call({action, id}, _from, %State{events: [event | _events]} = state)
      when action in [:get_vehicle, :get_vehicle_with_state] do
    result = exec(event, action)
    :ok = check_asked_for(action, event, result, state)
    %State{} = state = state |> sync_stream() |> mark_served(event)

    case {action, snapshot?(event), result} do
      {:get_vehicle, true, {:ok, %TeslaApi.Vehicle{state: "online"}}} ->
        {:reply, result, %State{state | pending_vehicle_data: {id, result}}}

      _ ->
        {:reply, result, advance_event(state)}
    end
  end

  def handle_call(:calls, _from, %State{calls: calls} = state) do
    {:reply, Enum.reverse(calls), state}
  end

  def handle_call(:interactions, _from, %State{interactions: interactions} = state) do
    {:reply, Enum.reverse(interactions), state}
  end

  def handle_call(:polls, _from, %State{polls: polls} = state) do
    {:reply, Enum.reverse(polls), state}
  end

  def handle_call({:record, interaction}, _from, state) do
    {:reply, :ok, note_interaction(state, interaction)}
  end

  # A {:held, reply} sign-in answers only on :release_sign_in, so a test can
  # act while the sign-in is still running.
  def handle_call({:sign_in, _tokens} = event, from, %State{pid: pid} = state) do
    send(pid, {ApiMock, event})

    case state.sign_in do
      {:exit, reason} -> {:stop, reason, state}
      {:held, reply} -> {:noreply, %State{state | held_sign_in: {from, reply}}}
      reply -> {:reply, reply, state}
    end
  end

  def handle_call({:stream, _vid, _receiver} = event, {caller, _tag}, %State{} = state) do
    {reply, state} = connect_stream(event, caller, state)
    {:reply, reply, state}
  end

  @impl true
  def handle_info({ref, vehicle_state}, %State{pause: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, deliver_between_polls(vehicle_state, %State{state | pause: nil})}
  end

  def handle_info(:release_sign_in, %State{held_sign_in: {from, reply}} = state) do
    GenServer.reply(from, reply)
    {:noreply, %State{state | held_sign_in: nil}}
  end

  def handle_info({:DOWN, ref, :process, _stub, _reason}, %State{stub_ref: ref} = state) do
    {:noreply, %State{state | stub: nil, stub_ref: nil}}
  end

  # A DOWN of a superseded stub: on a reconnect the vehicle's :stream call
  # may overtake the exiting stub's DOWN, so it can arrive once stub_ref
  # already names the new connection.
  def handle_info({:DOWN, _ref, :process, _stub, _reason}, %State{} = state) do
    {:noreply, state}
  end

  # In a characterization replay (the :vehicle option is set) the stream is
  # a connection stub per :stream answer — as in production one WebSockex
  # process per connection, which exits after :disconnect. The stub records
  # the vehicle's Stream.disconnect/1 cast here synchronously and then exits,
  # so the vehicle's monitor gets a real DOWN without any wall-clock wait
  # (the reconnect handler waits up to 1 s for it). It is linked to the vehicle
  # like the connection, so one takes the other down. Mock-based tests keep the
  # test process as the stream pid and see the cast themselves. The connect
  # is shared by the regular handler above and the proxy loop (await_proxy/6).
  defp connect_stream({:stream, vid, receiver} = event, caller, %State{pid: pid} = state) do
    send(pid, {ApiMock, event})

    state =
      if state.vehicle do
        stub = spawn_stub(self(), caller)
        %State{state | stub: stub, stub_ref: Process.monitor(stub)}
      else
        %State{state | stub: pid}
      end

    {{:ok, state.stub},
     %State{state | receiver: receiver, vid: vid} |> note_interaction({:stream, :connect})}
  end

  defp spawn_stub(mock, vehicle) do
    spawn(fn ->
      Process.link(vehicle)
      stub_loop(mock)
    end)
  end

  defp stub_loop(mock) do
    receive do
      {:"$websockex_cast", :disconnect} ->
        :ok = record_interaction(mock, {:stream, :disconnect})

      {:sync, from, ref} ->
        send(from, {:synced, ref})
        stub_loop(mock)

      {:disconnected, reason, %TeslaApi.Stream.State{} = stream} ->
        {:reconnect, _stream} =
          TeslaApi.Stream.handle_disconnect(%{reason: reason, attempt_number: 1}, stream)

        stub_loop(mock)
    end
  end

  # The serve-boundary sync of the stream side, mirroring the vehicle's
  # get_state sync: a disconnect the vehicle cast before the serve call is
  # in the stub's mailbox before this marker (send enqueues at once on one
  # node), so the stub has recorded it — attributed to the serve before —
  # by the time the marker is answered or the stub is down.
  defp sync_stream(%State{stub: nil} = state), do: state
  defp sync_stream(%State{vehicle: nil} = state), do: state

  defp sync_stream(%State{stub: stub, stub_ref: stub_ref} = state) do
    ref = make_ref()
    send(stub, {:sync, self(), ref})

    receive do
      {:"$gen_call", from, {:record, interaction}} ->
        GenServer.reply(from, :ok)
        sync_stream(note_interaction(state, interaction))

      {:synced, ^ref} ->
        state

      {:DOWN, ^stub_ref, :process, ^stub, _reason} ->
        %State{state | stub: nil, stub_ref: nil}
    after
      5_000 ->
        raise "the stream stub did not answer the serve-boundary sync within 5s"
    end
  end

  defp note_interaction(%State{interactions: acc, last_served: served} = state, interaction),
    do: %State{state | interactions: [{served, interaction} | acc]}

  # Characterization events arrive as {:indexed, index, closure}: the index
  # is the collector's serve index, so a snapshot's probe and strict serve
  # carry the same one.
  defp mark_served(%State{} = state, {tag, event})
       when tag in [:snapshot, :get_vehicle, :get_vehicle_with_state],
       do: mark_served(state, event)

  defp mark_served(%State{polls: []} = state, {:indexed, index, _fun}),
    do: %State{state | last_served: index}

  defp mark_served(%State{polls: [poll | polls]} = state, {:indexed, index, _fun}),
    do: %State{state | last_served: index, polls: [%{poll | served: index} | polls]}

  defp mark_served(%State{} = state, _event), do: state

  defp deliver_stream(_payload, %State{vehicle: nil}) do
    raise "stream deliveries require the :vehicle option on ApiMock — " <>
            "the serve boundary needs the vehicle process for its get_state sync"
  end

  defp deliver_stream(_payload, %State{receiver: nil}) do
    raise "stream event declared but the vehicle never connected the stream — " <>
            "place stream events after the API event that establishes the stream"
  end

  defp deliver_stream(payload, %State{vehicle: vehicle} = state) do
    # The process, not its name, which a restarted vehicle takes over.
    pid = GenServer.whereis(vehicle)

    proxy =
      Task.async(fn ->
        case push_stream(payload, state) do
          :stream_down -> await_down(pid)
          _pushed -> sync_vehicle(pid, state)
        end
      end)

    # During a poll, a delivery makes the vehicle send no fetch call: the
    # parked poll is its one fetch in flight, so a fetch the delivery triggers
    # finds it in progress and sends no request. Between two polls it does:
    # that call stays in the mailbox (:ignore_fetch) until the delivery is
    # over.
    await_proxy(proxy, "stream delivery", state, nil, :ignore_fetch, fn
      :ok, state, _last -> {:continue, state}
      :down, %State{} = state, _last -> {:down, %State{state | receiver: nil}}
    end)
  end

  # The connection takes the vehicle down with it.
  defp await_down(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :down
    end
  end

  # Only a scenario that declares the crash gets past it: any other fails
  # with the vehicle's exit reason.
  defp sync_vehicle(pid, %State{expect_restart: true}) do
    :sys.get_state(pid)
    :ok
  catch
    :exit, {reason, _call} when reason != :timeout -> :down
  end

  defp sync_vehicle(pid, %State{}) do
    :sys.get_state(pid)
    :ok
  end

  # A frame enters through the production frame handler, which validates it
  # before the receiver sees it, tagged with the id the vehicle connected
  # with; a status control reaches the receiver as TeslaApi.Stream emits it.
  # The handler arms its 30 s :timeout in the proxy, and for a garbled frame
  # the replacement of the connection; the replay drives no stream timeout and
  # no connection, so both are cancelled.
  defp push_stream({:frame, value, _time}, %State{vid: vid, receiver: receiver}) do
    msg = Jason.encode!(%{"msg_type" => "data:update", "tag" => "#{vid}", "value" => value})
    stream = %TeslaApi.Stream.State{vehicle_id: vid, receiver: receiver}

    {:ok, %TeslaApi.Stream.State{timer: timer, replace_timer: replace_timer}} =
      TeslaApi.Stream.handle_frame({:text, msg}, stream)

    for ref <- [timer, replace_timer], is_reference(ref), do: Process.cancel_timer(ref)
  end

  # The end of the connection enters through the production handler, which runs
  # in the process of the connection: raising there ends it.
  defp push_stream({:disconnected, reason}, %State{vid: vid, receiver: receiver, stub: stub}) do
    ref = Process.monitor(stub)

    send(
      stub,
      {:disconnected, reason, %TeslaApi.Stream.State{vehicle_id: vid, receiver: receiver}}
    )

    sync = make_ref()
    send(stub, {:sync, self(), sync})

    receive do
      {:synced, ^sync} -> :ok
      {:DOWN, ^ref, :process, ^stub, _reason} -> :stream_down
    end
  end

  defp push_stream(control, %State{receiver: receiver}), do: receiver.(control)

  defp deliver_call(_call, %State{vehicle: nil}) do
    raise "call deliveries require the :vehicle option on ApiMock — " <>
            "the serve boundary needs the vehicle process to invoke the call on"
  end

  defp deliver_call(:suspend_logging, %State{vehicle: vehicle} = state) do
    proxy = Task.async(fn -> Vehicle.suspend_logging(vehicle) end)
    await_call(proxy, :suspend_logging, state)
  end

  defp deliver_call(:resume_logging, %State{vehicle: vehicle} = state) do
    proxy = Task.async(fn -> Vehicle.resume_logging(vehicle) end)
    await_call(proxy, :resume_logging, state)
  end

  # The summary is a value, not an effect: the proxy returns it and the
  # struct is recorded as the call's reply.
  defp deliver_call(:summary, %State{vehicle: vehicle} = state) do
    proxy = Task.async(fn -> Vehicle.summary(vehicle) end)
    await_call(proxy, :summary, state)
  end

  # The production path minus the PubSub hop: Settings.update_car_settings/2
  # validates and writes the car_settings row; the persisted struct is then
  # sent to the vehicle exactly as its subscription would deliver it (the
  # SettingsMock replaces that subscription), and get_state proves the
  # vehicle applied it before the next API event is served.
  defp deliver_call({:update_car_settings, attrs}, %State{vehicle: vehicle} = state) do
    proxy =
      Task.async(fn ->
        {_state, %{car: car}} = :sys.get_state(vehicle)
        pre = %{car.settings | car: car}

        case TeslaMate.Settings.update_car_settings(pre, attrs) do
          {:ok, post} ->
            send(vehicle, post)
            :sys.get_state(vehicle)
            :ok

          {:error, %Ecto.Changeset{}} = rejection ->
            rejection
        end
      end)

    await_call(proxy, :update_car_settings, state)
  end

  # The production path of a geofence the user creates while the car is
  # online: Locations.create_geofence/1 writes the row and notifies the
  # vehicle, and get_state proves the vehicle looked up the geofence of its
  # shown position before the next API event is served.
  defp deliver_call({:create_geofence, attrs}, %State{vehicle: vehicle} = state) do
    proxy =
      Task.async(fn ->
        case TeslaMate.Locations.create_geofence(attrs) do
          {:ok, _geofence} ->
            :sys.get_state(vehicle)
            :ok

          {:error, %Ecto.Changeset{}} = rejection ->
            rejection
        end
      end)

    await_call(proxy, :create_geofence, state)
  end

  defp await_call(proxy, call, state) do
    await_proxy(proxy, "#{call} call", state, nil, :answer_fetch, fn
      :ok, state, last ->
        state = record_call(state, call, :ok)

        # Only a suspend that went through its strict fetch dooms the parked
        # poll; :ok on an already suspended, asleep or offline vehicle is a
        # no-op whose caller keeps its task.
        case :sys.get_state(state.vehicle) do
          {{:suspended, _}, _data} when last != nil -> {:suspended, last, state}
          _ -> {:continue, state}
        end

      %Vehicle.Summary{} = summary, state, _last ->
        {:continue, record_call(state, call, summary)}

      {:error, _reason} = rejection, state, _last ->
        # A rejection is outer behaviour — recorded into the golden's calls
        # section, not a harness error.
        {:continue, record_call(state, call, rejection)}
    end)
  end

  # An event between two polls is delivered once the poll before it is over: its
  # fetch task is gone, so it has sent its result, and get_state returns after
  # the vehicle has processed it. The timers stay held until then, so the
  # vehicle waits for the event instead of polling again. Any other answer lets
  # them run.
  defp await_pause(
         %State{events: [{:between_polls, _deliveries} | _], vehicle: vehicle} = state,
         poller
       ) do
    pause =
      Task.async(fn ->
        :down = await_down(poller)
        :sys.get_state(vehicle)
      end)

    %State{state | pause: pause}
  end

  defp await_pause(%State{} = state, _poller) do
    :ok = Clock.release_timers()
    state
  end

  # The event cuts the interval short that the vehicle was waiting for, so the
  # next poll does not follow it. That poll waits in the mailbox until the event
  # is delivered.
  defp deliver_between_polls({_state, %{task: nil}}, %State{} = state) do
    %State{events: [{:between_polls, deliveries} | events], vehicle: vehicle} = state
    _cut_short = Clock.take_interval()
    :ok = Clock.release_timers()

    {polls?, state} =
      Enum.reduce(deliveries, {false, %State{state | events: events}}, fn
        _delivery, {true, %State{}} ->
          raise "an event between polls leads to a poll before the last one of them is " <>
                  "delivered — the ones after it arrive during that poll, declare them " <>
                  "without between_polls"

        delivery, {false, state} ->
          deliver_in_pause(delivery, state)
      end)

    if not polls? do
      {vehicle_state, _data} = :sys.get_state(vehicle)

      raise "the event between polls leads to no poll in #{inspect(vehicle_state)} — " <>
              "declare it without between_polls, it then arrives during the next poll"
    end

    state
  end

  defp deliver_between_polls(_polling, %State{}), do: raise_polls_at_once()

  # Whether the vehicle polls because of the delivery, and the mock's state. A
  # vehicle that goes down with the connection starts again and polls at once.
  defp deliver_in_pause({:clock_delivery, set}, %State{} = state) do
    :ok = set.()
    {false, state}
  end

  defp deliver_in_pause({:stream_delivery, payload}, %State{} = state) do
    case deliver_stream(payload, state) do
      {:continue, state} -> {polls?(state), state}
      {:down, state} -> {true, state}
    end
  end

  defp deliver_in_pause({:call_delivery, :resume_logging}, %State{vehicle: vehicle} = state) do
    proxy = Task.async(fn -> Vehicle.resume_logging(vehicle) end)

    await_proxy(proxy, "resume_logging call", state, nil, :ignore_fetch, fn
      :ok, state, _last ->
        state = record_call(state, :resume_logging, :ok)
        {polls?(state), state}
    end)
  end

  defp deliver_in_pause({:call_delivery, :summary}, %State{vehicle: vehicle} = state) do
    proxy = Task.async(fn -> Vehicle.summary(vehicle) end)

    await_proxy(proxy, "summary call", state, nil, :ignore_fetch, fn
      %Vehicle.Summary{} = summary, state, _last ->
        {false, record_call(state, :summary, summary)}
    end)
  end

  # The timer held until the pause does not elapse any more: the vehicle polls
  # if it has set another one or is polling already.
  defp polls?(%State{vehicle: vehicle}) do
    case :sys.get_state(vehicle) do
      {_state, %{task: nil}} -> Clock.interval_set?()
      _polling -> true
    end
  end

  # A request that arrives while an event between polls is still to come: either
  # the poll before it asks a second time, or the vehicle has not waited before
  # it polls again.
  defp raise_no_pause(%State{polls: [%{pid: poller} | _before]}, poller) do
    raise "the event between polls is declared within a poll — the poll before it asks for " <>
            "the state and then for the data, declare one snapshot for both"
  end

  defp raise_no_pause(%State{}, _poller), do: raise_polls_at_once()

  # An interval of zero, such as after a discarded stale answer.
  defp raise_polls_at_once do
    raise "the event between polls finds no pause — after the answer before it, the vehicle " <>
            "polls again at once, declare the event after the answer to that poll"
  end

  # The proxy loop shared by the call seam and the stream seam, and by the
  # repair seam, whose proxy runs a repair the vehicle takes no part in:
  # while the proxy task drives the vehicle, the vehicle may call back into
  # this mock (a strict fetch, a stream connect) or the stub may report a
  # disconnect; the selective receive answers them until the proxy's result
  # arrives, which `finish` turns into the delivery's outcome. Only the call
  # seam answers fetch calls (:answer_fetch): the strict fetch is part of
  # the call handler, whereas a stream delivery causes none, since the
  # parked poll is the vehicle's one fetch in flight (see deliver_stream/2).
  defp await_proxy(%Task{ref: ref} = proxy, label, %State{} = state, last, fetch, finish) do
    receive do
      {:"$gen_call", from, {:fetch, action, _id}}
      when action in [:get_vehicle, :get_vehicle_with_state] and fetch == :answer_fetch ->
        # The vehicle's synchronous strict fetch inside the call handler —
        # answered from the queue through the regular exec path, so the serve
        # counts like any other (index, barrier, vacuity). The timer the vehicle
        # sets after it elapses.
        [event | _] = state.events
        result = exec(event, action)
        %State{} = state = state |> sync_stream() |> mark_served(event) |> advance_event()

        :ok = Clock.release_timers()
        GenServer.reply(from, result)
        await_proxy(proxy, label, state, result, fetch, finish)

      {:"$gen_call", {caller, _tag} = from, {:stream, _vid, _receiver} = event} ->
        # The vehicle's synchronous stream connect inside the handler (a
        # settings toggle on, a reconnecting stream control): answered like
        # the regular handler and attributed to last_served — the serve
        # before the delivery.
        {reply, state} = connect_stream(event, caller, state)
        GenServer.reply(from, reply)
        await_proxy(proxy, label, state, last, fetch, finish)

      {:"$gen_call", from, {:record, interaction}} ->
        # The stub reporting the vehicle's Stream.disconnect/1 cast inside
        # the handler (a settings toggle off, a reconnecting stream control).
        GenServer.reply(from, :ok)
        await_proxy(proxy, label, note_interaction(state, interaction), last, fetch, finish)

      {:DOWN, stub_ref, :process, _stub, _reason} when stub_ref == state.stub_ref ->
        await_proxy(proxy, label, %State{state | stub: nil, stub_ref: nil}, last, fetch, finish)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        finish.(result, sync_stream(state), last)

      {:DOWN, ^ref, :process, _pid, reason} ->
        raise "the #{label} proxy died: #{inspect(reason)}"

      {:DOWN, _stale_ref, :process, _stub, _reason} ->
        # A superseded stub's DOWN (see handle_info/2): the vehicle's :stream
        # call may overtake it, so stub_ref already names the new connection.
        await_proxy(proxy, label, state, last, fetch, finish)
    after
      5_000 ->
        raise "the declared #{label} did not complete within 5s"
    end
  end

  defp record_call(%State{calls: calls} = state, call, reply),
    do: %State{state | calls: [{call, reply} | calls]}

  # Events tagged with :get_vehicle or :get_vehicle_with_state may only be
  # consumed by that API call, allowing tests to pin which endpoint was used.
  defp exec({:snapshot, event}, action), do: exec(event, action)
  defp exec({:indexed, _index, fun}, action), do: exec(fun, action)

  defp exec({expected_action, event}, action)
       when expected_action in [:get_vehicle, :get_vehicle_with_state] do
    if expected_action != action do
      raise "expected #{inspect(expected_action)} to be called, but got #{inspect(action)}"
    end

    exec(event, action)
  end

  # Characterization serve closures take the API action so the harness can
  # tell one fetch cycle (probe + strict fetch) from two.
  defp exec(event, action) when is_function(event, 1), do: event.(action)
  defp exec(event, _action) when is_function(event, 0), do: event.()
  defp exec(event, _action), do: event

  defp snapshot?({:snapshot, _event}), do: true

  defp snapshot?({action, event}) when action in [:get_vehicle, :get_vehicle_with_state],
    do: snapshot?(event)

  defp snapshot?(_event), do: false

  # Tesla answers a request for the state without data.
  @no_data %{
    charge_state: nil,
    climate_state: nil,
    drive_state: nil,
    gui_settings: nil,
    vehicle_config: nil,
    vehicle_state: nil
  }

  defp answer(:get_vehicle, {:ok, %TeslaApi.Vehicle{} = vehicle}),
    do: {:ok, struct!(vehicle, @no_data)}

  defp answer(_action, result), do: result

  # Data nobody asked for would be missing in the replay without a word. The
  # tests without a vehicle of their own decide themselves what they answer.
  defp check_asked_for(:get_vehicle, event, result, %State{vehicle: vehicle})
       when vehicle != nil do
    if not snapshot?(event) and answer(:get_vehicle, result) != result do
      raise "the vehicle asks only for the state, but the answer carries data — declare the " <>
              "state alone, and the data as the answer to the poll that asks for it, or a " <>
              "snapshot if the same poll asks for both"
    end

    :ok
  end

  defp check_asked_for(_action, _event, _result, %State{}), do: :ok

  defp advance_event(%State{events: [_event]} = state),
    do: %State{state | pending_vehicle_data: nil}

  defp advance_event(%State{events: [_event | events]} = state),
    do: %State{state | events: events, pending_vehicle_data: nil}
end
