defmodule TeslaMate.Vehicles.Vehicle.ChargingTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMate.Log.{ChargingProcess, Drive}

  import ExUnit.CaptureLog

  @log_opts format: "[$level] $message\n",
            colors: [enabled: false]

  test "logs a full charging cycle", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0})},
      {:ok, charging_event(now_ts + 1, "Starting", 0.1, range: 1)},
      {:ok, charging_event(now_ts + 2, "Charging", 0.2, range: 2)},
      {:ok, charging_event(now_ts + 3, "Charging", 0.3, range: 3)},
      {:ok, charging_event(now_ts + 4, "Complete", 0.4, range: 4)},
      {:ok, charging_event(now_ts + 5, "Complete", 0.4, range: 4)},
      {:ok, charging_event(now_ts + 6, "Unplugged", 0.4, range: 4)},
      {:ok,
       online_event(now_ts + 7,
         drive_state: %{timestamp: now_ts + 7, latitude: 0.2, longitude: 0.2}
       )},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}, 400
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s0}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:"$websockex_cast", :disconnect}

    assert_receive {:insert_charge, %ChargingProcess{id: _process_id} = cproc,
                    %{
                      date: ^charge_start,
                      charge_energy_added: 0.1,
                      rated_battery_range_km: 1.61,
                      ideal_battery_range_km: 1.61
                    }}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging, since: s1}}}
    assert DateTime.diff(s0, s1, :nanosecond) < 0

    assert_receive {:insert_charge, ^cproc,
                    %{
                      date: _,
                      charge_energy_added: 0.2,
                      rated_battery_range_km: 3.22,
                      ideal_battery_range_km: 3.22
                    }}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging, since: ^s1}}}

    assert_receive {:insert_charge, ^cproc,
                    %{
                      date: _,
                      charge_energy_added: 0.3,
                      rated_battery_range_km: 4.83,
                      ideal_battery_range_km: 4.83
                    }}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging, since: ^s1}}}

    assert_receive {:insert_charge, ^cproc,
                    %{
                      date: _,
                      charge_energy_added: 0.4,
                      rated_battery_range_km: 6.44,
                      ideal_battery_range_km: 6.44
                    }}

    # Completed
    assert_receive {:complete_charging_process, ^cproc}

    start_date = DateTime.from_unix!(now_ts + 4, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{date: ^start_date}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s2}}}
    assert s2 == start_date

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: ^s2}}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    # the charging record must not outlive the :charging state
    assert {:online, %{current_charging_process: nil}} = :sys.get_state(name)

    refute_receive _
  end

  test "dates the charging process with its first charge, not with its position", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
    # The charge state of the Charging payload is older than its drive state.
    charge_ts = now_ts - 60_000

    charging =
      online_event(now_ts + 1,
        charge_state: %{
          timestamp: charge_ts,
          charging_state: "Charging",
          charge_energy_added: 0.1,
          ideal_battery_range: 1,
          battery_range: 1
        },
        drive_state: %{timestamp: now_ts + 1, latitude: 0.0, longitude: 0.0}
      )

    events = [
      {:ok, online_event(now_ts)},
      {:ok, charging},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    position_date = DateTime.from_unix!(now_ts + 1, :millisecond)
    charge_date = DateTime.from_unix!(charge_ts, :millisecond)

    assert_receive {:start_charging_process, _car, %{date: ^position_date}, ^charge_date,
                    [address_id: 1]}

    assert_receive {:insert_charge, %ChargingProcess{start_date: ^charge_date},
                    %{date: ^charge_date, charge_energy_added: 0.1}}
  end

  @tag :capture_log
  test "handles a connection loss when charging", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: +0.0, longitude: +0.0})},
      {:ok, charging_event(now_ts + 1, "Charging", 0.1)},
      {:ok, charging_event(now_ts + 2, "Charging", 0.2)},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "offline"}},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "unknown"}},
      {:ok, charging_event(now_ts + 3, "Charging", 0.3)},
      {:ok, charging_event(now_ts + 4, "Complete", 0.3)},
      {:ok, charging_event(now_ts + 5, "Complete", 0.3)},
      {:ok, charging_event(now_ts + 6, "Unplugged", 0.3)},
      {:ok,
       online_event(now_ts + 7,
         drive_state: %{timestamp: now_ts + 7, latitude: 0.2, longitude: 0.2}
       )},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:"$websockex_cast", :disconnect}

    assert_receive {:insert_charge, %ChargingProcess{id: _cproc_id} = cproc,
                    %{date: ^charge_start, charge_energy_added: 0.1}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.2}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.3}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.3}}
    assert_receive {:complete_charging_process, ^cproc}

    start_date = DateTime.from_unix!(now_ts + 4, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{date: ^start_date}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    refute_receive _
  end

  test "handles a invalid charge data", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: +0.0, longitude: +0.0})},
      {:ok, charging_event(now_ts + 1, "Charging", 0.1)},
      {:ok, %TeslaApi.Vehicle{state: "online", charge_state: nil}},
      {:ok, %TeslaApi.Vehicle{state: "online", charge_state: nil}},
      {:ok, %TeslaApi.Vehicle{state: "online", charge_state: nil}},
      {:ok, charging_event(now_ts + 3, "Charging", 0.3)},
      {:ok, charging_event(now_ts + 5, "Complete", 0.3)},
      {:ok,
       online_event(now_ts + 6,
         drive_state: %{timestamp: now_ts + 6, latitude: 0.2, longitude: 0.2}
       )},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:insert_charge, cproc, %{date: ^charge_start, charge_energy_added: 0.1}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    assert capture_log(@log_opts, fn ->
             assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.3}}
             assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}
           end) =~ "Discarded incomplete fetch result"

    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.3}}
    assert_receive {:complete_charging_process, ^cproc}

    start_date = DateTime.from_unix!(now_ts + 5, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {:insert_position, ^car, %{date: ^start_date}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    refute_receive _
  end

  test "Transitions directly into charging state", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, charging_event(now_ts, "Charging", 22)},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:"$websockex_cast", :disconnect}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    assert_receive {:insert_charge, _charging_event,
                    %{date: ^charge_start, charge_energy_added: 22}}

    refute_received _
  end

  @tag :capture_log
  test "transitions into asleep state", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: +0.0, longitude: +0.0})},
      {:ok, charging_event(now_ts + 1, "Charging", 0.1)},
      {:ok, charging_event(now_ts + 2, "Charging", 0.2)},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "asleep"}},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:"$websockex_cast", :disconnect}

    assert_receive {:insert_charge, %ChargingProcess{id: _cproc_id} = cproc,
                    %{date: ^charge_start, charge_energy_added: 0.1}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}
    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 0.2}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}
    assert_receive {:complete_charging_process, ^cproc}
    assert_receive {:start_state, ^car, :asleep, [date: _]}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

    refute_receive _
  end

  test "leaves the address blank if the lookup fails", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts + 1,
         charge_state: %{
           timestamp: now_ts + 1,
           charging_state: "Charging",
           charge_energy_added: 0.1
         },
         drive_state: %{timestamp: now_ts + 1, latitude: 99.9, longitude: 99.9}
       )}
    ]

    assert capture_log(@log_opts, fn ->
             :ok = start_vehicle(name, events)

             assert_receive {:find_address, %{latitude: 99.9, longitude: 99.9},
                             checked_out?: false},
                            400

             assert_receive {:start_charging_process, _car, %{latitude: 99.9, longitude: 99.9},
                             %DateTime{}, [address_id: nil]}

             assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}
           end) =~ "[warning] Address not found: :induced_error\n"
  end

  test "does not look up the address in import mode", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, charging_event(now_ts + 1, "Charging", 0.1)},
      {:error, :import_complete}
    ]

    :ok = start_vehicle(name, events, import?: true)

    assert_receive {:start_charging_process, _car, %{latitude: +0.0, longitude: +0.0},
                    %DateTime{}, [address_id: nil]},
                   400

    refute_received {:find_address, _, _}
  end

  test "keeps storing positions periodically while charging", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: +0.0, longitude: +0.0})},
      {:ok, charging_event(now_ts + 1, "Charging", 0.1, range: 1)},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events, store_position_interval: 50)

    assert_receive {:start_state, car, :online, date: _}, 400

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    %DateTime{}, _opts}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    # discard positions stored before/while entering :charging
    flush_positions()

    # the periodic store_position timeout must keep firing in the :charging state
    assert_receive {:insert_position, ^car, %{}}, 400
    assert_receive {:insert_position, ^car, %{}}, 400
  end

  # #6055: one poll is stored as one position, whichever transitions it
  # passes through.
  describe "a poll that ends or starts a charging process" do
    test "is stored once if it leaves :start into a charging process: as its position",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, charging_event(now_ts, "Charging", 0.1, range: 1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)

      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:start_charging_process, ^car, %{date: ^date}, ^date, _opts}
      refute_receive {:insert_position, _car_or_drive, %{date: ^date}}
    end

    test "is stored once if it ends a charging process", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, charging_event(now_ts, "Charging", 0.1, range: 1)},
        {:ok, charging_event(now_ts + 1, "Charging", 0.2, range: 2)},
        {:ok, charging_event(now_ts + 2, "Complete", 0.3, range: 3)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts + 2, :millisecond)

      assert_receive {:complete_charging_process, %ChargingProcess{}}
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:insert_position, ^car, %{date: ^date}}
      refute_receive {:insert_position, _car_or_drive, %{date: ^date}}
    end

    test "is stored once if it ends a charging process and starts a drive: as the drive's first position",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      unplugged_driving =
        online_event(now_ts + 1,
          drive_state: %{timestamp: now_ts + 1, latitude: 0.1, longitude: 0.1, shift_state: "D"},
          charge_state: %{timestamp: now_ts + 1, charging_state: "Disconnected"}
        )

      events = [
        {:ok, online_event(now_ts)},
        {:ok, charging_event(now_ts, "Charging", 0.1, range: 1)},
        {:ok, unplugged_driving},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts + 1, :millisecond)

      assert_receive {:complete_charging_process, %ChargingProcess{}}
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:start_drive, ^car, ^date}
      assert_receive {:insert_position, %Drive{}, %{date: ^date}}
      refute_receive {:insert_position, _car_or_drive, %{date: ^date}}
    end
  end

  defp flush_positions do
    receive do
      {:insert_position, _car_or_drive, _attrs} -> flush_positions()
    after
      0 -> :ok
    end
  end
end
