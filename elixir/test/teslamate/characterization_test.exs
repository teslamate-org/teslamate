defmodule TeslaMate.CharacterizationTest do
  use TeslaMate.DataCase, async: false

  alias TeslaMate.Characterization
  alias TeslaMate.Characterization.Clock

  test "no orphaned goldens" do
    assert Characterization.orphans() == []
  end

  test "a declared only: target exists" do
    assert Characterization.only_target_error() == nil
  end

  @tag :tmp_dir
  test "recording refuses an await already satisfied at the barrier", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario = %{
      "description" => "vacuity machinery probe",
      "car" => %{
        "eid" => 42,
        "vid" => 1000,
        "vin" => "5YJ3E1EA1KF000001",
        "model" => "3",
        "name" => "blue",
        "efficiency" => 0.153
      },
      "settings" => %{
        "use_streaming_api" => false,
        "suspend_after_idle_min" => 100_000,
        "suspend_min" => 100_000
      },
      "await" => %{"state" => "online"},
      "events" => [state_event("online"), park_event(t0 + 10_000)]
    }

    scenario_path = Path.join(tmp, "vacuous.json")
    File.write!(scenario_path, Jason.encode!(scenario))

    pair = %Characterization.Pair{
      name: "vacuous",
      scenario_path: scenario_path,
      golden_path: Path.join(tmp, "vacuous_golden.json"),
      golden_exists?: false,
      selftest?: false
    }

    assert_raise RuntimeError, ~r/already fully satisfied at the barrier/, fn ->
      Characterization.record_pair(pair)
    end
  end

  @tag :tmp_dir
  test "a declared restart that never happens fails the replay", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario = %{
      "description" => "expect_restart machinery probe",
      "car" => %{
        "eid" => 42,
        "vid" => 1000,
        "vin" => "5YJ3E1EA1KF000001",
        "model" => "3",
        "name" => "blue",
        "efficiency" => 0.153
      },
      "settings" => %{
        "use_streaming_api" => false,
        "suspend_after_idle_min" => 100_000,
        "suspend_min" => 100_000
      },
      "await" => %{"state" => "asleep"},
      "expect_restart" => true,
      "events" => [
        state_event("online"),
        park_event(t0 + 10_000),
        %{"vehicle" => %{"state" => "asleep"}}
      ]
    }

    scenario_path = Path.join(tmp, "no_crash.json")
    File.write!(scenario_path, Jason.encode!(scenario))

    pair = %Characterization.Pair{
      name: "no_crash",
      scenario_path: scenario_path,
      golden_path: Path.join(tmp, "no_crash_golden.json"),
      golden_exists?: false,
      selftest?: false
    }

    assert_raise ExUnit.AssertionError, ~r/the vehicle never went down/, fn ->
      Characterization.record_pair(pair)
    end
  end

  @tag :tmp_dir
  test "a scenario ending in a stream event raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("stream terminal probe", [
        park_event(1_704_067_200_000),
        %{"stream" => "1704067210000,0,621.4,60,10,120,52.5,13.4,0,,180,200,300"}
      ])

    assert_raise RuntimeError, ~r/cannot end in a stream, call, clock or repair event/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "stream_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "an unsupported stream_control raises naming the allowed controls", %{tmp_dir: tmp} do
    scenario =
      base_scenario("stream control probe", [
        %{"stream_control" => "reconnected"},
        park_event(1_704_067_200_000)
      ])

    assert_raise ArgumentError, ~r/unsupported stream_control "reconnected" — allowed:/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "stream_control", scenario))
    end
  end

  @tag :tmp_dir
  test "a scenario ending in an error event raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("error terminal probe", [
        park_event(1_704_067_200_000),
        %{"error" => "vehicle_unavailable"}
      ])

    assert_raise RuntimeError, ~r/cannot end in an error event/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "error_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "a terminal reached through a two-call cycle raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("two-call terminal probe", [
        state_event("online"),
        %{"error" => "vehicle_unavailable"},
        Map.delete(state_event("online"), "request")
      ])
      |> put_in(["settings", "use_streaming_api"], false)

    assert_raise RuntimeError, ~r/reached through a two-call cycle/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "two_call_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "a rejected call is recorded into the golden, not raised", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    strict =
      update_in(park_event(t0 + 10_000), ["vehicle", "vehicle_state"], fn vs ->
        Map.put(vs, "is_user_present", true)
      end)

    scenario =
      base_scenario(
        "rejected call probe",
        start_events(t0) ++
          [
            %{"call" => "suspend_logging"},
            strict,
            %{"vehicle" => %{"state" => "asleep"}}
          ]
      )
      |> Map.put("await", %{"state" => "asleep"})

    pair = tmp_pair(tmp, "rejected_call", scenario)
    Characterization.record_pair(pair)

    golden = pair.golden_path |> File.read!() |> Jason.decode!()
    assert golden["calls"] == [%{"suspend_logging" => %{"error" => "user_present"}}]
  end

  @tag :tmp_dir
  test "a scenario ending in a call event raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("call terminal probe", [
        park_event(1_704_067_200_000),
        %{"call" => "suspend_logging"}
      ])

    assert_raise RuntimeError, ~r/cannot end in a stream, call, clock or repair event/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "call_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "a scenario ending in a repair event raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("repair terminal probe", [
        park_event(1_704_067_200_000),
        %{"repair" => "elevation"}
      ])

    assert_raise RuntimeError, ~r/cannot end in a stream, call, clock or repair event/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "repair_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "an unsupported repair raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("repair whitelist probe", [
        %{"repair" => "charges"},
        park_event(1_704_067_200_000)
      ])

    assert_raise ArgumentError, ~r/unsupported repair "charges"/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "repair_whitelist", scenario))
    end
  end

  @tag :tmp_dir
  test "a close_drive repair without an open drive raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario(
        "close_drive without an open drive probe",
        start_events(1_704_067_200_000) ++
          [
            %{"repair" => "close_drive"},
            park_event(1_704_067_210_000)
          ]
      )

    # The repair runs in the API mock's proxy task, whose crash ends the
    # replay; the named error is in the log.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert_raise ExUnit.AssertionError, fn ->
          Characterization.record_pair(tmp_pair(tmp, "close_drive_without_drive", scenario))
        end
      end)

    assert log =~ "a close_drive repair needs exactly one open drive, found 0"
  end

  @tag :tmp_dir
  test "an unsupported call raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("call whitelist probe", [
        %{"call" => "busy?"},
        park_event(1_704_067_200_000)
      ])

    assert_raise ArgumentError, ~r/unsupported call/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "call_whitelist", scenario))
    end
  end

  @tag :tmp_dir
  test "a replay ending in :suspended raises", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario(
        "suspended terminal probe",
        start_events(t0) ++
          [
            %{"call" => "suspend_logging"},
            park_event(t0 + 10_000)
          ]
      )

    assert_raise RuntimeError, ~r/ends in :suspended/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "suspended_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "a clock event stepping backwards raises", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario("backward clock probe", [
        park_event(t0),
        %{"clock" => t0 - 1_000},
        park_event(t0 + 10_000)
      ])

    assert_raise RuntimeError, ~r/the clock only moves forward/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "backward_clock", scenario))
    end
  end

  @tag :tmp_dir
  test "the clock ticks on a timestamp-less serve, so a state row never collapses",
       %{tmp_dir: tmp} do
    scenario =
      base_scenario("clock tick probe", [
        state_event("online"),
        park_event(1_704_067_210_000),
        %{"vehicle" => %{"state" => "asleep"}}
      ])
      |> put_in(["settings", "use_streaming_api"], false)
      |> Map.put("await", %{"state" => "asleep"})

    pair = tmp_pair(tmp, "clock_tick", scenario)
    Characterization.record_pair(pair)

    golden = pair.golden_path |> File.read!() |> Jason.decode!()
    [online, _asleep] = golden["database"]["states"]
    assert online["start_date"] != online["end_date"]
    assert length(golden["mqtt"]["teslamate/cars/$car/since"]) == 2
  end

  @tag :tmp_dir
  test "a scenario ending in a clock event raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("clock terminal probe", [
        park_event(1_704_067_200_000),
        %{"clock" => 1_704_067_500_000}
      ])

    assert_raise RuntimeError, ~r/cannot end in a stream, call, clock or repair event/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "clock_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "update_car_settings refuses the enabled toggle with the restart rationale", %{
    tmp_dir: tmp
  } do
    scenario =
      base_scenario("settings enabled probe", [
        park_event(1_704_067_200_000),
        %{"call" => %{"update_car_settings" => %{"enabled" => false}}},
        park_event(1_704_067_210_000)
      ])

    assert_raise ArgumentError, ~r/refuses "enabled".*Vehicles.restart/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "settings_enabled", scenario))
    end
  end

  @tag :tmp_dir
  test "update_car_settings with an unknown field raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("settings unknown field probe", [
        park_event(1_704_067_200_000),
        %{"call" => %{"update_car_settings" => %{"suspend_after_idle_mins" => 1}}},
        park_event(1_704_067_210_000)
      ])

    assert_raise ArgumentError, ~r/unknown settings field "suspend_after_idle_mins"/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "settings_unknown", scenario))
    end
  end

  @tag :tmp_dir
  test "update_car_settings with no fields raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("settings empty probe", [
        park_event(1_704_067_200_000),
        %{"call" => %{"update_car_settings" => %{}}},
        park_event(1_704_067_210_000)
      ])

    assert_raise ArgumentError, ~r/needs at least one settings field/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "settings_empty", scenario))
    end
  end

  @tag :tmp_dir
  test "a summary call is pinned canonically — car masked, since a clock value", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario(
        "summary call probe",
        start_events(t0) ++
          [
            %{"call" => "summary"},
            park_event(t0 + 10_000)
          ]
      )

    pair = tmp_pair(tmp, "summary_call", scenario)
    Characterization.record_pair(pair)

    golden = pair.golden_path |> File.read!() |> Jason.decode!()
    assert [%{"summary" => summary}] = golden["calls"]
    assert summary["car"] == "$car"
    # since is the replay clock's value for the online row's start: the first payload's time.
    assert summary["since"] == "2024-01-01T00:00:00.000000Z"
    assert summary["state"] == "online"
    assert summary["battery_level"] == 80
  end

  @tag :tmp_dir
  test "expect_halt with a terminal the vehicle keeps polling after fails with the reason",
       %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario(
        "halt polling probe",
        start_events(t0) ++
          [
            park_event(t0 + 10_000),
            %{"error" => "vehicle_unavailable"}
          ]
      )
      |> Map.put("expect_halt", true)

    assert_raise ExUnit.AssertionError,
                 ~r/expect_halt is declared but the vehicle (kept polling: pending timeouts|served the terminal again)/,
                 fn ->
                   Characterization.record_pair(tmp_pair(tmp, "halt_polling", scenario))
                 end
  end

  @tag :tmp_dir
  test "expect_halt and expect_restart exclude each other", %{tmp_dir: tmp} do
    scenario =
      base_scenario("halt restart probe", [
        park_event(1_704_067_200_000),
        %{"error" => "not_signed_in"}
      ])
      |> Map.merge(%{
        "expect_halt" => true,
        "expect_restart" => true,
        "await" => %{"positions" => 1}
      })

    assert_raise RuntimeError, ~r/expect_halt and expect_restart exclude each other/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "halt_restart", scenario))
    end
  end

  @tag :tmp_dir
  test "expect_halt requires an error terminal", %{tmp_dir: tmp} do
    scenario =
      base_scenario("halt api terminal probe", [
        park_event(1_704_067_200_000),
        park_event(1_704_067_210_000)
      ])
      |> Map.put("expect_halt", true)

    assert_raise RuntimeError, ~r/expect_halt requires an error terminal/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "halt_api_terminal", scenario))
    end
  end

  @tag :tmp_dir
  test "an unknown mqtt setting raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("mqtt key probe", [park_event(1_704_067_200_000)])
      |> Map.put("mqtt", %{"prefix" => "ha"})

    assert_raise ArgumentError,
                 ~r/mqtt takes discovery, .*namespace.*, got keys \["prefix"\]/,
                 fn ->
                   Characterization.record_pair(tmp_pair(tmp, "mqtt_key", scenario))
                 end
  end

  @tag :tmp_dir
  test "an empty mqtt text raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("mqtt text probe", [park_event(1_704_067_200_000)])
      |> Map.put("mqtt", %{"namespace" => ""})

    assert_raise ArgumentError, ~r/mqtt.namespace must be a text, got ""/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "mqtt_text", scenario))
    end
  end

  @tag :tmp_dir
  test "an empty seed raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("seed empty probe", [%{"vehicle" => %{"state" => "asleep"}}])
      |> Map.put("seed", %{"positions" => []})

    assert_raise ArgumentError, ~r/seed.positions must not be empty/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "seed_empty", scenario))
    end
  end

  @tag :tmp_dir
  test "a seed row with an unknown field raises", %{tmp_dir: tmp} do
    scenario =
      base_scenario("seed unknown field probe", [%{"vehicle" => %{"state" => "asleep"}}])
      |> Map.put("seed", %{
        "positions" => [%{"date" => "2024-01-01T00:00:00Z", "unknown_field" => 1.0}]
      })

    assert_raise ArgumentError, ~r/unknown position field "unknown_field"/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "seed_unknown", scenario))
    end
  end

  @tag :tmp_dir
  test "an import seed state the changeset rejects raises", %{tmp_dir: tmp} do
    scenario =
      import_seed_scenario("import seed rejected probe", "1YYSA1YYYFF08YYYY", %{
        "state" => "parked",
        "start_date" => "2018-01-02T00:00:00Z"
      })

    assert_raise ArgumentError, ~r/seed.states row rejected/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "import_seed_rejected", scenario))
    end
  end

  @tag :tmp_dir
  test "an import seed whose car the import does not take raises", %{tmp_dir: tmp} do
    scenario =
      import_seed_scenario("import seed other car probe", "5YJ3E1EA1KF000001", %{
        "state" => "online",
        "start_date" => "2018-01-02T00:00:00Z"
      })

    assert_raise ArgumentError, ~r/not the seeded car/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "import_seed_other_car", scenario))
    end
  end

  @tag :tmp_dir
  test "a golden without the interactions section diverges from a replay that records one",
       %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario(
        "interactions probe",
        start_events(t0) ++
          [
            park_event(t0 + 10_000)
          ]
      )

    pair = tmp_pair(tmp, "interactions", scenario)
    Characterization.record_pair(pair)

    golden = pair.golden_path |> File.read!() |> Jason.decode!()
    assert golden["interactions"] == [%{"after_serve" => 1, "stream" => "connect"}]

    # The comparison is the harness's structural diff: a golden that lacks
    # the section diverges from the capture that carries it.
    assert {["interactions"], :__missing__, _} =
             Characterization.diff(Map.delete(golden, "interactions"), golden)
  end

  @tag :tmp_dir
  test "the polls section has what each poll asks for and the interval before it", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000
    snapshot = &Map.put(park_event(&1), "snapshot", true)

    scenario =
      base_scenario("polls probe", [
        snapshot.(t0),
        %{"call" => "suspend_logging"},
        park_event(t0 + 10_000),
        %{"call" => "resume_logging"},
        snapshot.(t0 + 20_000),
        park_event(t0 + 30_000)
      ])
      |> Map.update!(
        "settings",
        &Map.merge(&1, %{"suspend_min" => 10, "use_streaming_api" => false})
      )

    pair = tmp_pair(tmp, "polls", scenario)
    Characterization.record_pair(pair)
    golden = pair.golden_path |> File.read!() |> Characterization.read_golden()

    assert golden["polls"] == [
             "state, vehicle_data",
             "15 s: vehicle_data",
             "10 min: state, vehicle_data",
             "15 s: vehicle_data",
             "15 s: vehicle_data"
           ]

    changed = put_in(golden, ["polls", Access.at(2)], "10 s: state, vehicle_data")
    assert Characterization.diff(changed, golden) != nil
  end

  @tag :tmp_dir
  test "a running poll that fails without a suspend_logging call raises", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario("running_poll probe", [
        park_event(t0),
        %{"call" => "resume_logging", "running_poll" => %{"error" => "timeout"}},
        park_event(t0 + 10_000)
      ])

    assert_raise RuntimeError, ~r/a running_poll is an error next to a suspend_logging/, fn ->
      Characterization.record_pair(tmp_pair(tmp, "running_poll", scenario))
    end
  end

  test "a timer set while the timers are held does not elapse" do
    :ok = Clock.reset(1_704_067_200_000)
    assert Clock.fetch_timeout(1, :seconds) == 1

    :ok = Clock.hold_timers()
    assert Clock.fetch_timeout(1, :seconds) == :infinity
    assert Clock.take_interval() == "1 s"
    assert Clock.fetch_timeout(0, :seconds) == 0

    :ok = Clock.release_timers()
    assert Clock.fetch_timeout(1, :seconds) == 1
  end

  # The order of an answer and a timer set meanwhile would otherwise depend on
  # the load of the machine (resume_logging from suspended sets one of 1 s).
  test "a poll holds the timers until it is answered" do
    :ok = Clock.reset(1_704_067_200_000)
    test_pid = self()

    answer = fn ->
      send(test_pid, {:while_polling, Clock.fetch_timeout(1, :seconds)})
      {:ok, %TeslaApi.Vehicle{state: "asleep"}}
    end

    api = start_supervised!({ApiMock, events: [answer], pid: self(), vehicle: :no_vehicle})

    assert {:ok, %TeslaApi.Vehicle{state: "asleep"}} = ApiMock.get_vehicle(api, 42)
    assert_received {:while_polling, :infinity}
    assert Clock.fetch_timeout(1, :seconds) == 1
  end

  @online_with_data {:ok, %TeslaApi.Vehicle{state: "online", drive_state: %{power: 0}}}

  test "the answer to a request for the state carries no data" do
    :ok = Clock.reset(1_704_067_200_000)

    api =
      start_supervised!(
        {ApiMock, events: [snapshot: @online_with_data], pid: self(), vehicle: :no_vehicle}
      )

    assert {:ok, %TeslaApi.Vehicle{state: "online", drive_state: nil}} =
             ApiMock.get_vehicle(api, 42)

    assert ApiMock.get_vehicle_with_state(api, 42) == @online_with_data
  end

  @tag :capture_log
  test "data in the answer to a request for the state fails" do
    :ok = Clock.reset(1_704_067_200_000)
    {api, down} = start_monitored_api(:no_vehicle, [@online_with_data])

    assert {{%RuntimeError{}, _}, _call} = catch_exit(ApiMock.get_vehicle(api, 42))

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "the vehicle asks only for the state, but the answer carries data"
  end

  @tag :capture_log
  test "a snapshot whose data the poll does not ask for fails" do
    :ok = Clock.reset(1_704_067_200_000)
    {api, down} = start_monitored_api(:no_vehicle, snapshot: @online_with_data)

    assert {:ok, _state} = Task.await(Task.async(fn -> ApiMock.get_vehicle(api, 42) end))
    assert {{%RuntimeError{}, _}, _call} = catch_exit(ApiMock.get_vehicle(api, 42))

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "the poll before asked only for the state, but its snapshot carries data"
  end

  @between_polls {:between_polls, [{:call_delivery, :resume_logging}]}
  @online {:ok, %TeslaApi.Vehicle{state: "online"}}

  defmodule OnlineVehicle do
    @moduledoc "An online vehicle with the fetch task a resume_logging leaves it with."
    use GenServer

    def start_link({name, task}), do: GenServer.start_link(__MODULE__, task, name: name)

    @impl true
    def init(task), do: {:ok, {:online, %{task: nil, after_resume: task}}}

    @impl true
    def handle_call(:resume_logging, _from, {state, %{after_resume: task} = data}),
      do: {:reply, :ok, {state, %{data | task: task}}}
  end

  for {name, delivery} <- [
        {"call", {:call_delivery, :resume_logging}},
        {"frame", {:stream_delivery, {:frame, "1704067200000,,,,,,,,,,,,", :time}}}
      ] do
    @tag :capture_log
    test "a #{name} between polls that leads to no poll fails with the state" do
      :ok = Clock.reset(1_704_067_200_000)
      start_supervised!({OnlineVehicle, {:idle_vehicle, nil}})
      delivery = {:between_polls, [unquote(Macro.escape(delivery))]}
      {api, down} = start_monitored_api(:idle_vehicle, [@online, delivery])
      {:ok, _stub} = ApiMock.stream(api, 1000, fn _data -> :ok end)

      assert @online = Task.await(Task.async(fn -> ApiMock.get_vehicle(api, 42) end))

      assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _}}
      assert message =~ "the event between polls leads to no poll in :online"
    end
  end

  @tag :capture_log
  test "an event between polls after one that leads to a poll fails" do
    :ok = Clock.reset(1_704_067_200_000)
    start_supervised!({OnlineVehicle, {:polling_vehicle, :running}})
    resume = {:call_delivery, :resume_logging}

    {api, down} =
      start_monitored_api(:polling_vehicle, [@online, {:between_polls, [resume, resume]}])

    assert @online = Task.await(Task.async(fn -> ApiMock.get_vehicle(api, 42) end))

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "leads to a poll before the last one of them is delivered"
  end

  @tag :capture_log
  test "an event between polls within a poll that asks twice fails" do
    :ok = Clock.reset(1_704_067_200_000)
    {api, down} = start_monitored_api(:no_vehicle, [@online, @between_polls, @online])

    assert @online = ApiMock.get_vehicle(api, 42)
    assert {{%RuntimeError{}, _}, _call} = catch_exit(ApiMock.get_vehicle_with_state(api, 42))

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "the event between polls is declared within a poll"
  end

  # Without an interval, the next poll runs as soon as the vehicle has processed
  # the answer. Either the vehicle shows it or its request arrives first.
  @tag :capture_log
  test "an event between polls fails if the vehicle already polls again" do
    :ok = Clock.reset(1_704_067_200_000)
    vehicle = start_supervised!({Agent, fn -> {{:suspended, :online}, %{task: :running}} end})
    {api, down} = start_monitored_api(vehicle, [@online, @between_polls])

    assert @online = Task.await(Task.async(fn -> ApiMock.get_vehicle(api, 42) end))

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "the event between polls finds no pause"
  end

  @tag :capture_log
  test "an event between polls fails if the request of the next poll arrives before it" do
    :ok = Clock.reset(1_704_067_200_000)
    {api, down} = start_monitored_api(:no_vehicle, [@online, @between_polls, @online])

    assert @online = ApiMock.get_vehicle(api, 42)
    next_poll = Task.async(fn -> catch_exit(ApiMock.get_vehicle(api, 42)) end)
    assert {{%RuntimeError{}, _}, _call} = Task.await(next_poll)

    assert_receive {:DOWN, ^down, :process, ^api, {%RuntimeError{message: message}, _stacktrace}}
    assert message =~ "the event between polls finds no pause"
  end

  for {name, event} <- [
        {"a suspend_logging call", %{"call" => "suspend_logging"}},
        {"a running_poll",
         %{"call" => "resume_logging", "running_poll" => %{"error" => "timeout"}}},
        {"a vehicle", %{"vehicle" => %{"state" => "asleep"}}},
        {"a snapshot", %{"snapshot" => true, "vehicle" => %{"state" => "asleep"}}},
        {"an error", %{"error" => "timeout"}},
        {"a repair", %{"repair" => "elevation"}},
        {"a stream frame and a request", %{"stream" => "1704067200000", "request" => "state"}},
        {"a clock", %{"clock" => 1_704_067_200_000}}
      ] do
    @tag :tmp_dir
    test "between_polls next to #{name} raises", %{tmp_dir: tmp} do
      t0 = 1_704_067_200_000

      scenario =
        base_scenario("between_polls key probe", [
          park_event(t0),
          Map.put(unquote(Macro.escape(event)), "between_polls", true),
          park_event(t0 + 10_000)
        ])

      assert_raise ArgumentError,
                   ~r/"between_polls" is true next to a stream event, a resume/,
                   fn ->
                     Characterization.record_pair(tmp_pair(tmp, "between_polls_key", scenario))
                   end
    end
  end

  @tag :tmp_dir
  test "a mismatch on a dated row names the event whose cycle created it", %{tmp_dir: tmp} do
    t0 = 1_704_067_200_000

    scenario =
      base_scenario(
        "attribution probe",
        start_events(t0) ++
          [
            drive_event(t0 + 10_000, 52.516, 10_000.2),
            drive_event(t0 + 20_000, 52.52, 10_001.5),
            put_in(park_event(t0 + 30_000), ["vehicle", "vehicle_state", "odometer"], 10_001.6),
            %{"clock" => t0 + 60_000},
            %{"vehicle" => %{"state" => "asleep"}}
          ]
      )
      |> Map.put("await", %{"state" => "asleep"})

    pair = tmp_pair(tmp, "attribution", scenario)
    Characterization.record_pair(pair)
    golden = pair.golden_path |> File.read!() |> Jason.decode!()
    [_park, first_drive_position | _] = golden["database"]["positions"]
    assert first_drive_position["date"] == "2024-01-01T00:00:10.000000"

    # A non-date column of the row dated by the second payload: named exactly.
    tampered = put_in(golden, ["database", "positions", Access.at(1), "speed"], 999)
    message = Characterization.mismatch_message("attribution", tampered, golden, scenario)
    assert message =~ "first divergence at database.positions.[1].speed"

    assert message =~
             "created in the cycle of event 4 (vehicle, serve 3, timestamp 1704067210000)"

    # An end_date divergence names the closing event as well as the creating one.
    tampered =
      put_in(
        golden,
        ["database", "drives", Access.at(0), "end_date"],
        "1999-01-01T00:00:00.000000"
      )

    message = Characterization.mismatch_message("attribution", tampered, golden, scenario)
    assert message =~ "row dated 2024-01-01T00:00:10.000000 — created in the cycle of event 4"

    assert message =~
             "row closed 1999-01-01T00:00:00.000000 — closed before the first event (seed or clock-dated)"

    # With the golden's end_date masked, the capture's date is attributed.
    tampered = put_in(golden, ["database", "drives", Access.at(0), "end_date"], "<volatile>")
    tampered = put_in(tampered, ["database", "drives", Access.at(0), "distance"], 0)
    message = Characterization.mismatch_message("attribution", tampered, golden, scenario)
    assert message =~ "row dated 2024-01-01T00:00:10.000000 — created in the cycle of event 4"

    # The asleep row is clock-dated after the clock event: the distance, not a tick count.
    [_online, asleep] = golden["database"]["states"]

    assert Characterization.attribute_date(asleep["start_date"], scenario) ==
             "2 ms after event 7 (clock, value 1704067260000)"

    assert Characterization.attribute_date("2000-01-01T00:00:00.000000", scenario) ==
             "before the first event (seed or clock-dated)"
  end

  defp base_scenario(description, events) do
    %{
      "description" => description,
      "car" => %{
        "eid" => 42,
        "vid" => 1000,
        "vin" => "5YJ3E1EA1KF000001",
        "model" => "3",
        "name" => "blue",
        "efficiency" => 0.153
      },
      "settings" => %{
        "use_streaming_api" => true,
        "suspend_after_idle_min" => 100_000,
        "suspend_min" => 100_000
      },
      "events" => events
    }
  end

  # The files of 23_asleep_with_unreadable_date hold the car
  # 1YYSA1YYYFF08YYYY (vid 1111111111, an eid LineParser draws from
  # 1..65536); the seeded car takes a vid and an eid outside them, so only
  # the vin decides whether the import takes it.
  defp import_seed_scenario(description, vin, state) do
    %{
      "description" => description,
      "csv_import" => %{"directory" => "23_asleep_with_unreadable_date", "timezone" => "Etc/UTC"},
      "seed" => %{
        "car" => %{"eid" => 100_000, "vid" => 100_000, "vin" => vin},
        "states" => [state]
      }
    }
  end

  defp tmp_pair(tmp, name, scenario) do
    scenario_path = Path.join(tmp, "#{name}.json")
    File.write!(scenario_path, Jason.encode!(scenario))

    %Characterization.Pair{
      name: name,
      scenario_path: scenario_path,
      golden_path: Path.join(tmp, "#{name}_golden.json"),
      golden_exists?: false,
      selftest?: false
    }
  end

  defp start_monitored_api(vehicle, events) do
    api =
      {ApiMock, events: events, pid: self(), vehicle: vehicle}
      |> Supervisor.child_spec(restart: :temporary)
      |> start_supervised!()

    {api, Process.monitor(api)}
  end

  defp state_event(state),
    do: %{"request" => "state", "vehicle" => %{"state" => state, "display_name" => "blue"}}

  # What TeslaMate gets with streaming when it starts while the car is online.
  defp start_events(ts) do
    [
      state_event("online"),
      %{
        "between_polls" => true,
        "stream" => "#{ts},,10000,80,30,120,52.514521,13.350144,0,,240,230,120"
      },
      Map.put(park_event(ts), "request", "vehicle_data")
    ]
  end

  defp park_event(ts) do
    %{
      "vehicle" => %{
        "id" => 42,
        "vehicle_id" => 1000,
        "vin" => "5YJ3E1EA1KF000001",
        "state" => "online",
        "display_name" => "blue",
        "charge_state" => %{
          "timestamp" => ts,
          "battery_level" => 80,
          "usable_battery_level" => 79,
          "ideal_battery_range" => 250.0,
          "battery_range" => 240.0,
          "est_battery_range" => 230.5,
          "charging_state" => "Disconnected"
        },
        "drive_state" => %{
          "timestamp" => ts,
          "latitude" => 52.514521,
          "longitude" => 13.350144,
          "heading" => 120,
          "power" => 0,
          "shift_state" => nil,
          "speed" => nil
        },
        "climate_state" => %{
          "timestamp" => ts,
          "outside_temp" => 12.5,
          "inside_temp" => 18.0,
          "is_climate_on" => false
        },
        "vehicle_state" => %{
          "timestamp" => ts,
          "car_version" => "2026.20.1 abc123",
          "odometer" => 10_000.0,
          "locked" => true,
          "sentry_mode" => false,
          "is_user_present" => false
        },
        "vehicle_config" => %{
          "timestamp" => ts,
          "car_type" => "model3",
          "trim_badging" => "74d",
          "exterior_color" => "DeepBlue",
          "wheel_type" => "Pinwheel18",
          "spoiler_type" => "None"
        }
      }
    }
  end

  defp drive_event(ts, latitude, odometer) do
    park_event(ts)
    |> update_in(["vehicle", "drive_state"], fn drive ->
      Map.merge(drive, %{
        "latitude" => latitude,
        "shift_state" => "D",
        "speed" => 60,
        "power" => 15
      })
    end)
    |> put_in(["vehicle", "vehicle_state", "odometer"], odometer)
  end

  for pair <- Characterization.pairs() do
    prefix = if pair.selftest?, do: "selftest ", else: ""

    test "replays #{prefix}#{pair.name}" do
      Characterization.run(unquote(Macro.escape(pair)))
    end
  end
end
