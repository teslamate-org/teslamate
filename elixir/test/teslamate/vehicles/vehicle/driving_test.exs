defmodule TeslaMate.Vehicles.Vehicle.DrivingTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMate.Log
  alias TeslaMate.Log.Drive

  test "logs a full drive", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, drive_event(now_ts + 1, "D", 60)},
      {:ok, drive_event(now_ts + 2, "N", 30)},
      {:ok, drive_event(now_ts + 3, "R", -5)},
      {:ok,
       online_event(now_ts + 4,
         drive_state: %{timestamp: now_ts + 4, latitude: 0.2, longitude: 0.2}
       )}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts + 1, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s0}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, since: s1}}}
    # The D payload opens the online row and starts the drive: both are dated with it.
    assert s0 == start_date
    assert s1 == start_date

    # The drive is dated with its first position, the D payload.
    assert_receive {:start_drive, ^car, ^start_date}
    assert_receive {:insert_position, drive, %{date: ^start_date, longitude: 0.1, speed: 97}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, since: ^s1}}}

    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, since: ^s1}}}

    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: -8}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.2}}
    assert_receive {:close_drive, ^drive}
    assert_drive_addresses_put()

    start_date = DateTime.from_unix!(now_ts + 4, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s2}}}
    assert DateTime.diff(s1, s2, :nanosecond) < 0

    # the drive record and sub-state must not outlive the :driving state
    assert {:online, %{current_drive: nil, driving_status: nil}} = :sys.get_state(name)

    refute_receive _
  end

  @tag :capture_log
  test "handles a connection loss when driving", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok,
       online_event(now_ts, drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0})},
      {:ok, drive_event(now_ts + 1, "D", 50)},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "offline"}},
      {:error, :vehicle_unavailable},
      {:ok, %TeslaApi.Vehicle{state: "unknown"}},
      {:ok, drive_event(now_ts + 2, "D", 55)},
      {:ok, drive_event(now_ts + 3, "D", 40)},
      {:ok,
       online_event(now_ts + 4,
         drive_state: %{timestamp: now_ts + 4, latitude: 0.2, longitude: 0.2}
       )}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

    assert_receive {:start_drive, ^car, drive_start}
    assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 80}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 89}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 64}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.2}}
    assert_receive {:close_drive, ^drive}
    assert_drive_addresses_put()

    start_date = DateTime.from_unix!(now_ts + 4, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    refute_receive _
  end

  @tag :capture_log
  test "handles an empty drive_state", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, drive_event(now_ts + 0, "D", 5)},
      {:ok, drive_event(now_ts + 1, "D", 50)},
      {:ok, %TeslaApi.Vehicle{state: "online", drive_state: nil}},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

    assert_receive {:start_drive, ^car, drive_start}
    assert_receive {:insert_position, _drive, %{date: ^drive_start, longitude: 0.1, speed: 8}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    assert_receive {:insert_position, _drive, %{longitude: 0.1, speed: 80}}

    refute_receive _
  end

  test "transitions directly into driving state", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, drive_event(now_ts, "N", 0)}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

    assert_receive {:start_drive, ^car, drive_start}
    assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 0}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 0}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 0}}

    # ...

    refute_received _
  end

  test "shift state P does not trigger driving state", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, drive_event(now_ts, "P", 0)}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^date}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    refute_receive _
  end

  test "shift_state P ends the drive", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, drive_event(now_ts, "D", 5)},
      {:ok, drive_event(now_ts + 1, "D", 15)},
      {:ok, drive_event(now_ts + 2, "P", 0)}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

    assert_receive {:start_drive, ^car, drive_start}

    assert_receive {:insert_position, %Drive{id: 111} = drive,
                    %{date: ^drive_start, longitude: 0.1, speed: 8}}

    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 24}}
    assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 0}}
    assert_receive {:close_drive, ^drive}
    assert_drive_addresses_put()

    start_date = DateTime.from_unix!(now_ts + 2, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^start_date}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    refute_receive _
  end

  describe "addresses" do
    import ExUnit.CaptureLog

    @log_opts format: "[$level] $message\n",
              colors: [enabled: false]

    defp drive_events(now_ts, start, finish) do
      [
        {:ok, online_event(now_ts)},
        {:ok,
         online_event(now_ts + 1,
           drive_state: Map.merge(start, %{timestamp: now_ts + 1, shift_state: "D", speed: 30})
         )},
        {:ok, online_event(now_ts + 2, drive_state: Map.put(finish, :timestamp, now_ts + 2))}
      ]
    end

    test "leaves an address blank if its lookup fails", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events =
        drive_events(now_ts, %{latitude: 99.9, longitude: 99.9}, %{latitude: 0.2, longitude: 0.2})

      assert capture_log(@log_opts, fn ->
               :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

               assert_receive {:close_drive, %Drive{}}, 400
               assert_receive {:find_address, %{latitude: 99.9}, checked_out?: false}
               assert_receive {:find_address, %{latitude: 0.2}, checked_out?: false}
               assert_receive {:update_drive, %Drive{}, %{end_address_id: 1} = attrs}
               refute Map.has_key?(attrs, :start_address_id)
             end) =~ "[warning] Address not found: :induced_error\n"
    end

    @tag :capture_log
    test "does not write addresses if no lookup succeeds", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      position = %{latitude: 99.9, longitude: 99.9}
      events = drive_events(now_ts, position, position)

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      assert_receive {:close_drive, %Drive{}}, 400
      assert_receive {:find_address, %{latitude: 99.9}, checked_out?: false}
      assert_receive {:find_address, %{latitude: 99.9}, checked_out?: false}

      # The vehicle starts the next state only once it is done with the drive
      parked = DateTime.from_unix!(now_ts + 2, :millisecond)
      assert_receive {:start_state, _car, :online, date: ^parked}

      refute_received {:update_drive, _, _}
    end

    test "does not look up addresses in import mode", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events =
        drive_events(now_ts, %{latitude: 0.1, longitude: 0.1}, %{latitude: 0.2, longitude: 0.2}) ++
          [{:error, :import_complete}]

      :ok = start_vehicle(name, events, import?: true)

      assert_receive {:close_drive, %Drive{}}, 400

      # The vehicle starts the next state only once it is done with the drive
      parked = DateTime.from_unix!(now_ts + 2, :millisecond)
      assert_receive {:start_state, _car, :online, date: ^parked}

      refute_received {:find_address, _, _}
      refute_received {:update_drive, _, _}
    end
  end

  describe "when offline" do
    defp drive_event(ts, pos, speed, lvl, range, added) do
      {:ok,
       online_event(
         ts,
         drive_state: %{
           timestamp: ts,
           latitude: pos,
           longitude: pos,
           shift_state: "D",
           speed: speed
         },
         charge_state: %{
           battery_level: lvl,
           ideal_battery_range: range,
           timestamp: ts,
           charge_energy_added: added
         }
       )}
    end

    @tag :capture_log
    # A poll is stored as one position. The charging process inferred from
    # the gained range starts at the drive's last position, which it
    # references.
    test "starts a charging process inferred from range gained offline at the drive's last position",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, 0),
          drive_event(now_ts + 1, 0.15, 30, 20, 200, 0)
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 20) ++
          [drive_event(now_ts + 1 + :timer.minutes(5), 0.2, 20, 80, 300, 45)]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      last_date = DateTime.from_unix!(now_ts + 1, :millisecond)

      assert_receive {:insert_position, %Drive{} = drive, %{date: ^last_date} = attrs}, 300
      assert_receive {:close_drive, ^drive}, 300

      # LogMock hands back the stored position as Log.Position built from attrs.
      position = struct!(Log.Position, attrs)
      assert_receive {:start_charging_process, _car, ^position, _start_date, _opts}, 300
      refute_received {:insert_position, _car_or_drive, %{date: ^last_date}}
    end

    test "interprets a significant offline period while driving with SOC gains as charge session",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, 0),
          drive_event(now_ts + 1, 0.1, 30, 20, 200, 0)
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 20) ++
          [
            drive_event(now_ts + 1 + :timer.minutes(5), 0.2, 20, 80, 300, 45),
            {:ok,
             online_event(now_ts + 1 + :timer.minutes(5) + 1,
               drive_state: %{
                 timestamp: now_ts + 1 + :timer.minutes(5) + 1,
                 latitude: 0.3,
                 longitude: 0.3
               }
             )}
          ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      refute_receive _, 50
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}

      # Logs previous drive because of timeout
      assert_receive {:close_drive, ^drive}, 300
      assert_drive_addresses_put()

      # Logs a charge session based on the available data
      start_date =
        now
        |> DateTime.add(1, :millisecond)
        |> DateTime.truncate(:millisecond)

      end_date =
        now
        |> DateTime.add(1, :millisecond)
        |> DateTime.add(5 * 60, :second)
        |> DateTime.truncate(:millisecond)

      assert_receive {:find_address, %{latitude: 0.1, longitude: 0.1}, checked_out?: false}

      assert_receive {:start_charging_process, ^car, %{latitude: 0.1, longitude: 0.1},
                      ^start_date, [address_id: 1]}

      assert_receive {:insert_charge, charging_id,
                      %{date: ^start_date, charge_energy_added: 0, charger_power: 0}}

      assert_receive {:insert_charge, ^charging_id,
                      %{date: ^end_date, charge_energy_added: 45, charger_power: 0}}

      assert_receive {:complete_charging_process, ^charging_id}

      d1 = DateTime.from_unix!(now_ts + 1 + :timer.minutes(5), :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d1}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.2, speed: 32}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.3}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      d2 = DateTime.from_unix!(now_ts + 1 + :timer.minutes(5) + 1, :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d2}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    @tag :capture_log
    test "times out a drive when being offline for to long",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        drive_event(now_ts, 0.1, 30, 20, 200, nil),
        drive_event(now_ts, 0.1, 30, 20, 200, nil),
        {:ok, %TeslaApi.Vehicle{state: "offline"}}
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      # Timeout
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}, 200
      assert_receive {:close_drive, ^drive}, 1200
      assert_drive_addresses_put()

      # After drive timeout, vehicle stays offline → state machine must transition to :offline
      assert_receive {:start_state, ^car, :offline, [date: _]}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}
      refute_received {:insert_position, ^car, _attrs}
    end

    @tag :capture_log
    test "transitions to offline state when vehicle stays offline after drive times out (underground parking)",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      # Vehicle loses network (underground parking) and never comes back online
      events = [
        {:ok, online_event(now_ts)},
        drive_event(now_ts, 0.1, 30, 20, 200, nil),
        drive_event(now_ts, 0.1, 30, 20, 200, nil),
        {:ok, %TeslaApi.Vehicle{state: "offline"}}
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      # Drive is closed after timeout
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}, 200
      assert_receive {:close_drive, ^drive}, 1200
      assert_drive_addresses_put()

      # Regression: state must transition to :offline, not stay stuck in :driving state
      assert_receive {:start_state, ^car, :offline, [date: _]}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}
      refute_received {:insert_position, ^car, _attrs}
    end

    test "times out a drive when rececing sleep event", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        drive_event(now_ts, 0.1, 30, 20, 200, nil),
        drive_event(now_ts + 1, 0.1, 30, 20, 200, nil),
        {:ok, %TeslaApi.Vehicle{state: "asleep"}}
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      # Timeout
      assert_receive {:close_drive, ^drive}, 1200
      assert_drive_addresses_put()
      assert_receive {:start_state, _car, :asleep, [date: _]}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

      refute_receive _
    end

    # Live, the asleep reading that ends a drive is read again from :start, and
    # the asleep state starts at the repeated reading. In an import, the next
    # read is the next row, so the asleep state starts at the row that ended
    # the drive.
    for {mode, opts, terminal, expected} <- [
          {"is read again live", [], [], 2},
          {"starts the asleep state at that row in an import", [import?: true],
           [{:error, :import_complete}], 1}
        ] do
      @tag :capture_log
      test "an asleep reading that times out a drive #{mode}", %{test: name} do
        now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

        events = [
          {:snapshot, {:ok, online_event(now_ts)}},
          {:ok, drive_event(now_ts + 1, "D", 30)},
          {:ok, drive_event(now_ts + 2, "D", 30)},
          {:ok, dated_event("asleep", now_ts + 3)},
          {:ok, dated_event("asleep", now_ts + 4)}
          | unquote(Macro.escape(terminal))
        ]

        opts = Keyword.put(unquote(opts), :settings, %{use_streaming_api: false})
        :ok = start_vehicle(name, events, opts)

        assert_receive {:start_state, car, :online, date: _}
        assert_receive {:start_drive, ^car, _drive_start}
        assert_receive {:close_drive, _drive}

        asleep = DateTime.from_unix!(now_ts + 2 + unquote(expected), :millisecond)
        assert_receive {:start_state, ^car, :asleep, date: ^asleep}
        refute_receive {:start_state, _, _, _}
      end
    end

    # The offline reading after a drive timed out while offline ends the
    # drive: live it is read again from :start, in an import the offline state
    # starts at its row.
    for {mode, opts, terminal, expected} <- [
          {"is read again live", [], [], 20},
          {"starts the offline state at that row in an import", [import?: true],
           [{:error, :import_complete}], 19}
        ] do
      @tag :capture_log
      test "an offline reading after a drive timed out #{mode}", %{test: name} do
        # an hour ago: the drive times out at the first check while offline
        now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
        start_ts = now_ts - :timer.hours(1)

        # The 1st to 16th offline readings count the drive unavailable, the
        # 17th marks it offline, the 18th times it out, the 19th ends it.
        offline = for i <- 1..20, do: {:ok, dated_event("offline", start_ts + 2 + i)}

        events =
          [
            {:snapshot, {:ok, online_event(start_ts)}},
            {:ok, drive_event(start_ts + 1, "D", 30)},
            {:ok, drive_event(start_ts + 2, "D", 30)}
          ] ++ offline ++ unquote(Macro.escape(terminal))

        opts = Keyword.put(unquote(opts), :settings, %{use_streaming_api: false})
        :ok = start_vehicle(name, events, opts)

        assert_receive {:start_state, car, :online, date: _}
        assert_receive {:start_drive, ^car, _drive_start}
        assert_receive {:close_drive, _drive}, 1000

        offline = DateTime.from_unix!(start_ts + 2 + unquote(expected), :millisecond)
        assert_receive {:start_state, ^car, :offline, date: ^offline}, 1000
        refute_receive {:start_state, _, _, _}
      end
    end

    @tag :capture_log
    test "logs a drive after a significant offline period while driving",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, nil),
          drive_event(now_ts + 1, 0.1, 30, 20, 200, nil),
          held({:ok, %TeslaApi.Vehicle{state: "offline"}})
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 20) ++
          [
            drive_event(now_ts + 1 + :timer.minutes(15), 0.2, 20, 19, 190, nil),
            {:ok,
             online_event(now_ts + 1 + :timer.minutes(15) + 1,
               drive_state: %{
                 timestamp: now_ts + 1 + :timer.minutes(15) + 1,
                 latitude: 0.3,
                 longitude: 0.3
               }
             )}
          ]

      :ok = start_vehicle(name, events)

      d0 = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^d0}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      assert_receive :continue?
      refute_receive _
      send(:"api_#{name}", :continue)
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}

      # Logs previous drive
      assert_receive {:close_drive, ^drive}, 250
      assert_drive_addresses_put()

      d1 = DateTime.from_unix!(now_ts + 1 + :timer.minutes(15), :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d1}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, _drive, %{date: ^drive_start, longitude: 0.2, speed: 32}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, drive, %{longitude: 0.3}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      d2 = DateTime.from_unix!(now_ts + 1 + :timer.minutes(15) + 1, :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d2}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    @tag :capture_log
    test "continues a drive after a short offline period while driving",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, nil),
          drive_event(now_ts + 1, 0.1, 30, 20, 200, nil)
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 16) ++
          [
            drive_event(now_ts + :timer.minutes(4), 0.2, 20, 19, 190, nil),
            {:ok,
             online_event(now_ts + :timer.minutes(4) + 1,
               drive_state: %{
                 timestamp: now_ts + :timer.minutes(4) + 1,
                 latitude: 0.3,
                 longitude: 0.3
               }
             )}
          ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      d0 = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^d0}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      refute_receive _, 50

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, drive, %{longitude: 0.2, speed: 32}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.3}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      d1 = DateTime.from_unix!(now_ts + :timer.minutes(4) + 1, :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d1}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    @tag :capture_log
    test "reconnects the stream when a drive resumes after an offline period",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, nil),
          drive_event(now_ts + 1, 0.1, 30, 20, 200, nil)
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 20) ++
          [
            drive_event(now_ts + 1 + :timer.minutes(4), 0.2, 20, 19, 190, nil),
            {:ok,
             online_event(now_ts + 1 + :timer.minutes(4) + 1,
               drive_state: %{
                 timestamp: now_ts + 1 + :timer.minutes(4) + 1,
                 latitude: 0.3,
                 longitude: 0.3
               }
             )}
          ]

      :ok = start_vehicle(name, events)

      d0 = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^d0}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      # Vehicle goes offline: the stream is disconnected
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}, 500

      # Vehicle comes back online mid-drive: the stream is reconnected
      assert_receive {ApiMock, {:stream, 1000, _}}, 500

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, drive, %{longitude: 0.2, speed: 32}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.3}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      d1 = DateTime.from_unix!(now_ts + 1 + :timer.minutes(4) + 1, :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d1}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    @tag :capture_log
    test "reconnects the stream when a drive resumes after a short unavailability",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events =
        [
          {:ok, online_event(now_ts)},
          drive_event(now_ts, 0.1, 30, 20, 200, nil),
          drive_event(now_ts + 1, 0.1, 30, 20, 200, nil)
        ] ++
          List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, 16) ++
          [
            drive_event(now_ts + :timer.minutes(4), 0.2, 20, 19, 190, nil),
            {:ok,
             online_event(now_ts + :timer.minutes(4) + 1,
               drive_state: %{
                 timestamp: now_ts + :timer.minutes(4) + 1,
                 latitude: 0.3,
                 longitude: 0.3
               }
             )}
          ]

      :ok = start_vehicle(name, events)

      d0 = DateTime.from_unix!(now_ts, :millisecond)
      assert_receive {:start_state, car, :online, date: ^d0}
      assert_receive {ApiMock, {:stream, 1000, _}}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 0.1, speed: 48}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.1, speed: 48}}

      # Vehicle becomes unavailable: the stream is disconnected
      assert_receive {:"$websockex_cast", :disconnect}

      # Vehicle comes back online mid-drive: the stream is reconnected
      assert_receive {ApiMock, {:stream, 1000, _}}, 500

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
      assert_receive {:insert_position, drive, %{longitude: 0.2, speed: 32}}
      assert_receive {:insert_position, ^drive, %{longitude: 0.3}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      d1 = DateTime.from_unix!(now_ts + :timer.minutes(4) + 1, :millisecond)
      assert_receive {:start_state, ^car, :online, date: ^d1}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end
  end

  describe "geofencing" do
    alias TeslaMate.Locations.GeoFence

    test "changes geofence when enterling or leaving", %{test: name} do
      ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      drive_event = fn s, lat, lng, t ->
        online_event(t,
          drive_state: %{timestamp: t, shift_state: s, latitude: lat, longitude: lng}
        )
      end

      events = [
        {:ok, online_event(ts)},
        {:ok, drive_event.("D", 90, 45, ts + 1)},
        {:ok, drive_event.("D", 90, 45.1, ts + 2)},
        {:ok, drive_event.("D", 90, 45.2, ts + 3)},
        {:ok, drive_event.("D", 90, 45.1, ts + 4)},
        {:ok, drive_event.("P", 90, 45, ts + 5)}
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      assert_receive {:start_state, car, :online, date: _}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, geofence: %GeoFence{name: "South Pole"}}}}

      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, longitude: 45}}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, geofence: %GeoFence{name: "South Pole"}}}}

      assert_receive {:insert_position, ^drive, %{longitude: 45.1}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, geofence: nil}}}

      assert_receive {:insert_position, ^drive, %{longitude: 45.2}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, geofence: nil}}}

      assert_receive {:insert_position, ^drive, %{longitude: 45.1}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, geofence: nil}}}

      assert_receive {:insert_position, ^drive, %{longitude: 45}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      assert_receive {:start_state, ^car, :online, date: _}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, geofence: %GeoFence{name: "South Pole"}}}}

      refute_receive _
    end
  end

  # One poll is stored as one position, whichever transitions it passes
  # through.
  describe "a poll that ends or starts a drive" do
    test "is stored once if it ends a drive: as the drive's last position", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts + 1, "D", 30)},
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, drive_event(now_ts + 3, "P", 0)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      parked = DateTime.from_unix!(now_ts + 3, :millisecond)

      assert_receive {:insert_position, %Drive{} = drive, %{date: ^parked}}
      assert_receive {:close_drive, ^drive}
      assert_receive {:start_state, _car, :online, date: ^parked}
      refute_receive {:insert_position, _car_or_drive, %{date: ^parked}}
    end

    test "is stored once if it leaves :start into a drive: as the drive's first position",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts, "D", 30)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts, :millisecond)

      assert_receive {:start_state, car, :online, date: ^date}
      assert_receive {:start_drive, ^car, ^date}
      assert_receive {:insert_position, %Drive{}, %{date: ^date}}
      refute_receive {:insert_position, _car_or_drive, %{date: ^date}}
    end

    # The poll is stored once, as the drive's last position, which the
    # charging process references as its position.
    test "is stored once if it ends a drive and starts a charging process: as the drive's last position, which the charging process references",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      parked_charging =
        online_event(now_ts + 3,
          drive_state: %{timestamp: now_ts + 3, latitude: 0.1, longitude: 0.1, shift_state: "P"},
          charge_state: %{
            timestamp: now_ts + 3,
            charging_state: "Charging",
            charge_energy_added: 0.1
          }
        )

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts + 1, "D", 30)},
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, parked_charging},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      date = DateTime.from_unix!(now_ts + 3, :millisecond)

      assert_receive {:insert_position, %Drive{} = drive, %{date: ^date} = attrs}
      assert_receive {:close_drive, ^drive}
      assert_receive {:start_state, car, :online, date: ^date}

      # LogMock hands back the stored position as Log.Position built from attrs.
      position = struct!(Log.Position, attrs)
      assert_receive {:start_charging_process, ^car, ^position, _charge_start, _opts}
      refute_receive {:insert_position, _car_or_drive, %{date: ^date}}
    end
  end
end
