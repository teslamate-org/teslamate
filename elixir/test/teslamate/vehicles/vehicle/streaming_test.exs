defmodule TeslaMate.Vehicles.Vehicle.StreamingTest do
  use TeslaMate.VehicleCase, async: false

  import ExUnit.CaptureLog

  alias TeslaMate.Locations.GeoFence
  alias TeslaMate.Log.Drive
  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaApi.Stream

  defp stream(name, data) do
    base_attrs = %{
      shift_state: nil,
      est_lat: 42.10,
      est_lng: 42.00,
      speed: 0,
      odometer: 1000,
      elevation: 10,
      est_heading: 120,
      est_range: 200,
      range: 180,
      heading: 300,
      power: 0,
      soc: 60,
      time: nil
    }

    send(name, {:stream, struct!(Stream.Data, Map.merge(base_attrs, data))})
  end

  # Sends frames without a shift state until the deadline, each processed
  # before the next, and fails on any fetch served before the deadline.
  defp stream_until(name, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      stream(name, %{time: DateTime.utc_now()})
      :sys.get_state(name)

      receive do
        {:vehicle_data, served_at, _result} when served_at < deadline ->
          flunk("fetched #{deadline - served_at} ms before the Retry-After deadline")
      after
        10 -> stream_until(name, deadline)
      end
    else
      :ok
    end
  end

  # Starts a drive with a stream position while the next poll is held, then
  # serves that poll.
  defp start_streamed_drive(name, now) do
    drive = start_streamed_drive_holding_poll(name, now)
    serve_held_poll(name)

    drive
  end

  defp start_streamed_drive_holding_poll(name, now) do
    assert_receive {:start_state, car, :online, date: _}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)

    assert_receive :continue?
    stream(name, %{shift_state: "D", est_lat: 0.1, est_lng: 0.1, elevation: 7, time: now})
    assert_receive {:start_drive, ^car, ^now}
    assert_receive {:insert_position, %Drive{} = drive, %{date: ^now, elevation: 7}}

    drive
  end

  defp serve_held_poll(name), do: send(:"api_#{name}", :continue)

  # Starts streaming and suspends logging; the first poll while suspended is
  # held. Relying on the stream, it only asks whether the car is online.
  defp suspend_holding_poll(name, events, settings \\ %{}) do
    :ok = start_vehicle(name, events, settings: Map.put(settings, :use_streaming_api, true))

    assert_receive {:start_state, car, :online, date: _}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}
    assert_receive :continue?

    car
  end

  # The answer of the vehicle endpoint, which tells only the state.
  defp online_only, do: {:ok, %TeslaApi.Vehicle{state: "online"}}

  defp date(ts), do: DateTime.from_unix!(ts, :millisecond)

  describe "driving" do
    @log_opts format: "[$level] $message
",
              colors: [enabled: false]

    @tag :capture_log
    test "starts a drive", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
        held({:error, :closed}),
        {:error, :closed},
        {:error, :closed},
        {:error, :closed},
        {:error, :closed},
        {:ok,
         online_event(now_ts + 10,
           drive_state: %{
             timestamp: now_ts + 10,
             latitude: 42.91,
             longitude: 42.81,
             shift_state: "P",
             speed: 0,
             power: 0
           }
         )},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive :continue?
      stream(name, %{shift_state: "P", time: now})

      # A frame as new as the poll is the later arrival: shown at once.
      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, shift_state: "P", latitude: 42.1, elevation: 10}}}

      refute_receive _

      stream(name, %{shift_state: "D", speed: 10, power: 5, elevation: 1, time: now})

      # No transient summary: broadcast once the drive has started
      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start} = position}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, speed: 16, power: 5, elevation: 1}}}

      # One broadcast for the frame that started the drive
      refute_receive {:pubsub, {:broadcast, _, _, %Summary{}}}

      assert position == %{
               latitude: 42.1,
               longitude: 42.0,
               speed: 16,
               battery_level: 60,
               date: now,
               elevation: 1,
               odometer: 1609.344,
               power: 5
             }

      stream(name, %{
        shift_state: "D",
        speed: 15,
        power: 10,
        est_lat: 42.31,
        elevation: 2,
        time: now
      })

      assert_receive {:insert_position, ^drive,
                      %{speed: 24, power: 10, latitude: 42.31, elevation: 2}}

      assert_receive {:pubsub,
                      {:broadcast, _, _, %Summary{state: :driving, speed: 24, power: 10}}}

      stream(name, %{
        shift_state: "N",
        speed: 20,
        power: 2,
        est_lat: 42.32,
        elevation: 3,
        time: now
      })

      assert_receive {:insert_position, ^drive,
                      %{speed: 32, power: 2, latitude: 42.32, elevation: 3}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, speed: 32, power: 2}}}

      stream(name, %{
        shift_state: "R",
        speed: 3,
        power: 1,
        est_lat: 42.33,
        elevation: 4,
        time: now
      })

      assert_receive {:insert_position, ^drive,
                      %{speed: 5, power: 1, latitude: 42.33, elevation: 4}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, speed: 5, power: 1}}}

      send(:"api_#{name}", :continue)
      stream(name, %{shift_state: "P", speed: nil, power: nil, elevation: 5, time: now})

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, shift_state: "P", speed: nil, elevation: 5}}}

      assert_receive {:insert_position, ^drive, %{speed: 0, power: 0}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      assert_receive {:start_state, ^car, :online, date: _}

      # The newer poll shows its position; the elevation is the newest frame's.
      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, latitude: 42.91, speed: 0, elevation: 5}}}

      refute_receive _
    end

    test "updates the geofence from streaming positions", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok,
         online_event(now_ts,
           drive_state: %{timestamp: now_ts, latitude: 90, longitude: 45}
         )},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{latitude: 90, longitude: 45}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :online, geofence: %GeoFence{name: "South Pole"}}}}

      stream(name, %{shift_state: "D", est_lat: 90, est_lng: 45, time: now})
      assert_receive {:start_drive, ^car, drive_start}
      assert_receive {:insert_position, drive, %{date: ^drive_start, latitude: 90, longitude: 45}}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, geofence: %GeoFence{name: "South Pole"}}}}

      stream(name, %{shift_state: "D", est_lat: 90, est_lng: 45.01, time: now})
      assert_receive {:insert_position, ^drive, %{latitude: 90, longitude: 45.01}}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, geofence: %GeoFence{name: "Garage"}}}}

      stream(name, %{shift_state: "D", est_lat: 90, est_lng: 45.1, time: now})
      assert_receive {:insert_position, ^drive, %{latitude: 90, longitude: 45.1}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, geofence: nil}}}

      stream(name, %{shift_state: "D", est_lat: 90, est_lng: 45, time: now})
      assert_receive {:insert_position, ^drive, %{latitude: 90, longitude: 45}}

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :driving, geofence: %GeoFence{name: "South Pole"}}}}
    end

    # Every frame without D/N/R schedules an immediate fetch while driving;
    # none of them may fetch before the Retry-After of a 429 has passed.
    @tag :capture_log
    test "waits for the Retry-After of a 429 although frames keep arriving", %{test: name} do
      test_pid = self()
      now_ts = DateTime.to_unix(DateTime.utc_now(), :millisecond)
      # The test clock counts the Retry-After seconds as milliseconds.
      retry_after = 300

      notify_when_served = fn result ->
        fn ->
          send(test_pid, {:vehicle_data, System.monotonic_time(:millisecond), result})
          result
        end
      end

      events = [
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts, "D", 30)},
        notify_when_served.({:error, :too_many_request, retry_after}),
        notify_when_served.({:ok, drive_event(now_ts, "D", 30)})
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_drive, _car, %DateTime{}}
      assert_receive {:vehicle_data, rejected_at, {:error, :too_many_request, ^retry_after}}
      deadline = rejected_at + retry_after

      :ok = stream_until(name, deadline)

      assert_receive {:vehicle_data, fetched_at, {:ok, _vehicle}}
      assert fetched_at >= deadline
      assert {:driving, _data} = :sys.get_state(name)
    end

    test "discards fetch result", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        held(
          {:ok,
           online_event(now_ts + 0,
             drive_state: %{
               timestamp: now_ts + 0,
               latitude: 42.91,
               longitude: 42.81,
               shift_state: "P",
               speed: 0,
               power: 0
             }
           )}
        ),
        held(
          {:ok,
           online_event(now_ts + 4,
             drive_state: %{
               timestamp: now_ts + 4,
               latitude: 42.91,
               longitude: 42.81,
               shift_state: "P",
               speed: 0,
               power: 0
             }
           )}
        ),
        fn -> Process.sleep(10_000) end
      ]

      d1 = DateTime.from_unix!(now_ts + 1, :millisecond)
      d2 = DateTime.from_unix!(now_ts + 2, :millisecond)
      d3 = DateTime.from_unix!(now_ts + 2, :millisecond)
      d4 = DateTime.from_unix!(now_ts + 4, :millisecond)

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      stream(name, %{shift_state: "D", time: d1})
      assert_receive {:start_drive, ^car, ^d1}
      assert_receive {:insert_position, drive, %{date: ^d1}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving, elevation: 10}}}

      stream(name, %{shift_state: "D", time: d2})
      assert_receive {:insert_position, ^drive, %{date: ^d2}}

      assert_receive :continue?
      refute_receive _

      assert capture_log(@log_opts, fn ->
               stream(name, %{shift_state: "P", speed: nil, power: nil, time: d3})

               assert_receive {:pubsub,
                               {:broadcast, _, _,
                                %Summary{state: :driving, shift_state: "P", speed: nil}}}

               send(:"api_#{name}", :continue)

               assert_receive :continue?
               refute_receive _
             end) =~ """
             Discarded stale fetch result: [
               now: %TeslaApi.Vehicle.State.Drive{
                 active_route_destination: nil,
                 active_route_energy_at_arrival: nil,
                 active_route_latitude: nil,
                 active_route_longitude: nil,
                 active_route_miles_to_arrival: nil,
                 active_route_minutes_to_arrival: nil,
                 active_route_traffic_minutes_delay: nil,
                 gps_as_of: nil,
                 heading: nil,
                 latitude: 42.91,
                 longitude: 42.81,
                 native_latitude: nil,
                 native_location_supported: nil,
                 native_longitude: nil,
                 native_type: nil,
                 power: 0,
                 shift_state: \"P\",
                 speed: 0,
                 timestamp: #{now_ts}
               },
               last: %TeslaApi.Vehicle.State.Drive{
                 active_route_destination: nil,
                 active_route_energy_at_arrival: nil,
                 active_route_latitude: nil,
                 active_route_longitude: nil,
                 active_route_miles_to_arrival: nil,
                 active_route_minutes_to_arrival: nil,
                 active_route_traffic_minutes_delay: nil,
                 gps_as_of: nil,
                 heading: 120,
                 latitude: 42.1,
                 longitude: 42.0,
                 native_latitude: nil,
                 native_location_supported: nil,
                 native_longitude: nil,
                 native_type: nil,
                 power: 0,
                 shift_state: \"D\",
                 speed: 0,
                 timestamp: #{DateTime.to_unix(d1, :millisecond)}
               }
             ]
             """

      send(:"api_#{name}", :continue)

      assert_receive {:insert_position, ^drive, %{date: ^d4, speed: 0, power: 0}}
      assert_receive {:close_drive, ^drive}
      assert_drive_addresses_put()

      assert_receive {:start_state, ^car, :online, date: ^d4}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _
    end

    @tag :capture_log
    test "discards stale stream data", %{test: name} do
      now = DateTime.utc_now()
      now_ts = now |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      refute_receive _

      assert capture_log(@log_opts, fn ->
               stream(name, %{shift_state: "P", time: DateTime.add(now, -1, :second)})

               # The drive fields are older than the poll's; its charge state is
               # dated 0, so the frame's battery level is the newest.
               assert_receive {:pubsub,
                               {:broadcast, _, _,
                                %Summary{
                                  state: :online,
                                  shift_state: nil,
                                  latitude: nil,
                                  battery_level: 60
                                }}}

               refute_receive _
             end) =~ "Received stale stream data"
    end
  end

  # drive_event/3 polls the position {0.1, 0.1}.
  describe "terrain elevation of polled drive positions" do
    setup do
      TerrainMock.declare([{{0.1, 0.1}, {:ok, 42}}])
      on_exit(fn -> TerrainMock.declare([]) end)
    end

    @tag :capture_log
    test "is looked up once no stream position arrived since the poll before the previous one",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        held({:ok, drive_event(now_ts + 1, "D", 30)}),
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, drive_event(now_ts + 3, "D", 30)},
        {:ok, drive_event(now_ts + 4, "D", 30)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive(name, now)

      d1 = date(now_ts + 1)
      d2 = date(now_ts + 2)
      d3 = date(now_ts + 3)
      d4 = date(now_ts + 4)

      assert_receive {:insert_position, ^drive, %{date: ^d1, elevation: nil}}
      # The first poll without a stream position since the poll before.
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: nil}}
      # The second one in a row.
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d4, elevation: 42}}
    end

    @tag :capture_log
    test "is not looked up for a single poll without a stream position since the poll before",
         %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        held({:ok, drive_event(now_ts + 1, "D", 30)}),
        {:ok, drive_event(now_ts + 2, "D", 30)},
        held({:ok, drive_event(now_ts + 3, "D", 30)}),
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive(name, now)

      d1 = date(now_ts + 1)
      d2 = date(now_ts + 2)
      d3 = date(now_ts + 3)

      assert_receive {:insert_position, ^drive, %{date: ^d1, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: nil}}

      assert_receive :continue?
      stream(name, %{shift_state: "D", est_lat: 0.1, est_lng: 0.1, elevation: 8, time: d2})
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: 8}}
      send(:"api_#{name}", :continue)

      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: nil}}
    end

    @tag :capture_log
    test "is not looked up again until two polls follow a stream position", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        held({:ok, drive_event(now_ts + 1, "D", 30)}),
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, drive_event(now_ts + 3, "D", 30)},
        held({:ok, drive_event(now_ts + 4, "D", 30)}),
        {:ok, drive_event(now_ts + 5, "D", 30)},
        {:ok, drive_event(now_ts + 6, "D", 30)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive(name, now)

      [d1, d2, d3, d4, d5, d6] = Enum.map(1..6, &date(now_ts + &1))

      assert_receive {:insert_position, ^drive, %{date: ^d1, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 42}}

      assert_receive :continue?
      stream(name, %{shift_state: "D", est_lat: 0.1, est_lng: 0.1, elevation: 8, time: d3})
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 8}}
      send(:"api_#{name}", :continue)

      assert_receive {:insert_position, ^drive, %{date: ^d4, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d5, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d6, elevation: 42}}
    end

    # The stream stays connected but sends no D/N/R frame.
    @tag :capture_log
    test "is not looked up for the first two polls of a new drive", %{test: name} do
      now_ts = DateTime.to_unix(DateTime.utc_now(), :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts + 1, "D", 30)},
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, drive_event(now_ts + 3, "D", 30)},
        {:ok, drive_event(now_ts + 4, "P", 0)},
        {:ok, drive_event(now_ts + 5, "D", 30)},
        {:ok, drive_event(now_ts + 6, "D", 30)},
        {:ok, drive_event(now_ts + 7, "D", 30)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      [d0, d1, d2, d3, d4, d5, d6, d7] = Enum.map(0..7, &date(now_ts + &1))

      assert_receive {:start_state, car, :online, date: _}
      # A position of the car, not of a drive.
      assert_receive {:insert_position, ^car, %{date: ^d0, elevation: nil}}

      assert_receive {:start_drive, ^car, ^d1}
      assert_receive {:insert_position, %Drive{} = drive, %{date: ^d1, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d4, elevation: 42}}
      assert_receive {:close_drive, ^drive}

      assert_receive {:start_state, ^car, :online, date: ^d4}

      # The poll that ended the drive is the drive's last position.
      refute_receive {:insert_position, _car_or_drive, %{date: ^d4}}

      assert_receive {:start_drive, ^car, ^d5}
      assert_receive {:insert_position, %Drive{} = drive, %{date: ^d5, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d6, elevation: nil}}
      assert_receive {:insert_position, ^drive, %{date: ^d7, elevation: 42}}
    end

    @tag :capture_log
    test "is looked up for every polled position without streaming", %{test: name} do
      now_ts = DateTime.to_unix(DateTime.utc_now(), :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, drive_event(now_ts, "P", 0)},
        {:ok, drive_event(now_ts + 1, "D", 30)},
        {:ok, drive_event(now_ts + 2, "D", 30)},
        {:ok, drive_event(now_ts + 3, "P", 0)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

      [d0, d1, d2, d3] = Enum.map(0..3, &date(now_ts + &1))

      assert_receive {:start_state, car, :online, date: _}
      # A position of the car, not of a drive.
      assert_receive {:insert_position, ^car, %{date: ^d0, elevation: 42}}
      assert_receive {:start_drive, ^car, ^d1}
      assert_receive {:insert_position, %Drive{} = drive, %{date: ^d1, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d2, elevation: 42}}
      assert_receive {:insert_position, ^drive, %{date: ^d3, elevation: 42}}
      assert_receive {:close_drive, ^drive}
      assert_receive {:start_state, ^car, :online, date: ^d3}

      # The poll that ended the drive is the drive's last position.
      refute_receive {:insert_position, _car_or_drive, %{date: ^d3}}
    end
  end

  describe "a poll without a driving gear while driving" do
    for {gear, shift_state} <- [{"in P", "P"}, {"without a gear", nil}] do
      @tag :capture_log
      @tag shift_state: shift_state
      test "#{gear} dated before the newest stream position does not end the drive",
           %{test: name, shift_state: shift_state} do
        now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
        [start, poll, frame, parked] = for n <- 1..4, do: date(now_ts + n)

        events = [
          {:ok, online_event(now_ts)},
          held({:ok, drive_event(now_ts + 2, shift_state, 0)}),
          held({:ok, drive_event(now_ts + 4, "P", 0)}),
          fn -> Process.sleep(10_000) end
        ]

        :ok = start_vehicle(name, events)
        drive = start_streamed_drive_holding_poll(name, start)

        stream(name, %{shift_state: "D", time: frame})
        assert_receive {:insert_position, ^drive, %{date: ^frame}}

        serve_held_poll(name)
        assert_receive {:insert_position, ^drive, %{date: ^poll}}

        # The next fetch proves that the poll has been handled.
        assert_receive :continue?
        refute_received {:close_drive, _drive}

        serve_held_poll(name)
        assert_receive {:insert_position, ^drive, %{date: ^parked}}
        assert_receive {:close_drive, ^drive}
      end
    end

    @tag :capture_log
    test "dated like the newest stream position ends the drive", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      [start, newest] = for n <- 1..2, do: date(now_ts + n)

      events = [
        {:ok, online_event(now_ts)},
        held({:ok, drive_event(now_ts + 2, "P", 0)}),
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive_holding_poll(name, start)

      stream(name, %{shift_state: "D", est_lat: 0.2, time: newest})
      assert_receive {:insert_position, ^drive, %{date: ^newest, latitude: 0.2}}

      serve_held_poll(name)
      assert_receive {:insert_position, ^drive, %{date: ^newest, latitude: 0.1}}
      assert_receive {:close_drive, ^drive}
    end
  end

  # The drive ends at its newest position, whichever of poll and frame arrived
  # last, so a charging process that starts earlier would overlap the drive.
  describe "a charging process inferred from range gained offline while driving" do
    defp soc_event(ts, battery_level, range) do
      online_event(ts,
        drive_state: %{
          timestamp: ts,
          latitude: 0.1,
          longitude: 0.1,
          shift_state: "D",
          speed: 30
        },
        charge_state: %{
          timestamp: ts,
          battery_level: battery_level,
          ideal_battery_range: range
        }
      )
    end

    defp offline(n), do: List.duplicate({:ok, %TeslaApi.Vehicle{state: "offline"}}, n)

    @tag :capture_log
    test "starts at the newest stream position if an older poll arrived after it",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      [start, poll, frame] = for n <- 1..3, do: date(now_ts + n)

      events =
        [{:ok, online_event(now_ts)}, held({:ok, soc_event(now_ts + 2, 20, 200)})] ++
          offline(20) ++
          [
            {:ok, soc_event(now_ts + 3 + :timer.minutes(5), 80, 300)},
            fn -> Process.sleep(10_000) end
          ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive_holding_poll(name, start)

      stream(name, %{shift_state: "D", est_lat: 0.2, soc: 19, time: frame})
      assert_receive {:insert_position, ^drive, %{date: ^frame}}

      serve_held_poll(name)
      assert_receive {:insert_position, ^drive, %{date: ^poll}}

      assert_receive {:close_drive, ^drive}

      assert_receive {:start_charging_process, _car, %{date: ^frame, latitude: 0.2}, ^frame,
                      _opts}

      assert_receive {:insert_charge, _cproc, %{date: ^frame, battery_level: 20}}
    end

    @tag :capture_log
    test "starts at the newest stream position if it arrived after the last poll",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
      [start, poll, frame] = for n <- 1..3, do: date(now_ts + n)
      [first_offline | offline] = offline(20)

      events =
        [
          {:ok, online_event(now_ts)},
          held({:ok, soc_event(now_ts + 2, 20, 200)}),
          held(first_offline)
        ] ++
          offline ++
          [
            {:ok, soc_event(now_ts + 3 + :timer.minutes(5), 80, 300)},
            fn -> Process.sleep(10_000) end
          ]

      :ok = start_vehicle(name, events)
      drive = start_streamed_drive(name, start)
      assert_receive {:insert_position, ^drive, %{date: ^poll}}

      assert_receive :continue?
      stream(name, %{shift_state: "D", est_lat: 0.2, soc: 19, time: frame})
      assert_receive {:insert_position, ^drive, %{date: ^frame}}
      serve_held_poll(name)

      assert_receive {:close_drive, ^drive}

      assert_receive {:start_charging_process, _car, %{date: ^frame, latitude: 0.2}, ^frame,
                      _opts}

      assert_receive {:insert_charge, _cproc, %{date: ^frame, battery_level: 19}}
    end
  end

  describe "charging" do
    @tag :capture_log
    test "starts charging", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
        held({:error, :closed}),
        {:ok, charging_event(now_ts + 1, "Charging", 0.0)},
        {:ok, charging_event(now_ts + 2, "Charging", 1.0)},
        {:ok, charging_event(now_ts + 3, "Stopped", 1.1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive :continue?
      stream(name, %{shift_state: nil, power: -1, time: now})
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, power: -1}}}
      send(:"api_#{name}", :continue)

      assert_receive {:find_address, %{latitude: +0.0}, checked_out?: false}

      assert_receive {:start_charging_process, ^car, %{latitude: +0.0}, charge_start,
                      [address_id: 1]}

      assert_receive {:insert_charge, cproc, %{date: ^charge_start, charge_energy_added: +0.0}}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

      assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 1.0}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

      assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 1.1}}
      assert_receive {:complete_charging_process, ^cproc}

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      refute_receive _
    end
  end

  describe "suspended" do
    test "fetches the vehicle state if the stream becomes inactive", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        held({:ok, %TeslaApi.Vehicle{state: "asleep"}}),
        fn -> Process.sleep(10_000) end
      ]

      :ok =
        start_vehicle(name, events,
          settings: %{use_streaming_api: true, suspend_min: 999_999_999}
        )

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert :ok = Vehicle.suspend_logging(name)
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

      send(name, {:stream, :inactive})

      assert_receive :continue?
      send(:"api_#{name}", :continue)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

      refute_receive _
    end

    @tag :capture_log
    test "does not fetch again if the stream becomes inactive while a fetch is in progress",
         %{test: name} do
      # the test config logs warnings and up only
      Logger.put_module_level(Vehicle, :info)
      on_exit(fn -> Logger.delete_module_level(Vehicle) end)

      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        held({:ok, %TeslaApi.Vehicle{state: "asleep"}}),
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events, settings: %{use_streaming_api: true})

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert :ok = Vehicle.suspend_logging(name)
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

      # the suspend poll is held: a fetch is in progress
      assert_receive :continue?

      assert capture_log(@log_opts, fn ->
               send(name, {:stream, :inactive})
               :sys.get_state(name)
             end) =~ "[info] Fetch already in progress ..."

      send(:"api_#{name}", :continue)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

      refute_receive _
    end

    @tag :capture_log
    test "discards stale stream data when suspended", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
        {:ok, online_event(now_ts + 1, drive_state: %{timestamp: now_ts + 1})},
        {:ok, online_event(now_ts + 2, drive_state: %{timestamp: now_ts + 2})},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert :ok = Vehicle.suspend_logging(name)
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

      assert capture_log(@log_opts, fn ->
               stream(name, %{shift_state: "D", time: DateTime.add(now, -1, :millisecond)})

               # The drive fields are older than the poll's; its charge state is
               # dated 0, so the frame's battery level is the newest.
               assert_receive {:pubsub,
                               {:broadcast, _, _,
                                %Summary{
                                  state: :suspended,
                                  shift_state: nil,
                                  latitude: nil,
                                  battery_level: 60
                                }}}

               refute_receive _
             end) =~ "Received stale stream data"
    end

    # A poll that relies on the stream only asks whether the car is online; as
    # without streaming, it fetches the vehicle data once the car is online.
    test "polls as without streaming once the stream reports a disconnect loop",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state, {:ok, drive_event(now_ts + 3, "D", 30)}},
        fn -> Process.sleep(10_000) end
      ]

      car = suspend_holding_poll(name, events)

      send(name, {:stream, :too_many_disconnects})
      assert_receive {:"$websockex_cast", :disconnect}
      # The held poll blocks the API mock, which the reconnect calls too. The
      # test process stands in for the stream and does not go down: the
      # vehicle waits up to 1 s for that before it reconnects.
      serve_held_poll(name)
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func), 1_500

      assert_receive {:start_drive, ^car, _date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    end

    test "polls as without streaming once the stream reports garbled data", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state, {:ok, drive_event(now_ts + 3, "D", 30)}},
        fn -> Process.sleep(10_000) end
      ]

      car = suspend_holding_poll(name, events)

      send(name, {:stream, {:blind, :garbled}})
      serve_held_poll(name)

      assert_receive {:start_drive, ^car, _date}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :driving}}}
    end

    test "relies on the stream again once it delivers a valid frame", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      # Every poll only asks whether the car is online, until it is asleep.
      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep"}}},
        fn -> Process.sleep(10_000) end
      ]

      car = suspend_holding_poll(name, events)

      send(name, {:stream, {:blind, :garbled}})
      stream(name, %{time: DateTime.utc_now()})
      serve_held_poll(name)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
    end

    test "polls as without streaming once the stream was silent for suspend_min",
         %{test: name} do
      me = self()
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state,
         fn ->
           send(me, :vehicle_data)
           {:ok, online_event(now_ts + 3)}
         end},
        fn -> Process.sleep(10_000) end
      ]

      # The test clock lets a minute pass in 60 ms: the stream, which sent no
      # frame since it connected, is silent for suspend_min after 600 ms.
      _car = suspend_holding_poll(name, events, %{suspend_min: 10})

      Process.sleep(700)
      refute_received :vehicle_data
      serve_held_poll(name)

      assert_receive :vehicle_data
    end

    @tag :capture_log
    test "stays blind to silence across a connection until a frame, and logs both once",
         %{test: name} do
      # the test config logs warnings and up only
      Logger.put_module_level(Vehicle, :info)
      on_exit(fn -> Logger.delete_module_level(Vehicle) end)

      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        # Polling as without streaming, a poll asks whether the car is online
        # and then fetches its data.
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state, held({:ok, online_event(now_ts + 3)})},
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state, held({:ok, online_event(now_ts + 4)})},
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep"}}},
        fn -> Process.sleep(10_000) end
      ]

      log =
        capture_log(@log_opts, fn ->
          # Idle for good, the car keeps trying to sleep at short intervals.
          car =
            suspend_holding_poll(name, events, %{suspend_min: 10, suspend_after_idle_min: 999_999})

          # The test clock lets a minute pass in 60 ms: the stream, which sent
          # no frame since it connected, is silent for suspend_min after 600 ms.
          Process.sleep(700)
          serve_held_poll(name)

          # Silent, the poll fetches the vehicle data; connecting ends no silence.
          assert_receive :continue?
          send(name, {:stream, {:blind, :connection}})
          send(name, {:stream, :connected})
          :sys.get_state(name)
          serve_held_poll(name)

          # Still silent, the poll fetches the vehicle data; a frame ends it.
          assert_receive :continue?
          stream(name, %{time: DateTime.utc_now()})
          :sys.get_state(name)
          serve_held_poll(name)

          # Relying on the stream, the poll only asks whether the car is online.
          assert_receive {:start_state, ^car, :asleep, [date: _]}
        end)

      assert [_] = Regex.scan(~r/Stream is blind/, log)
      assert log =~ "[info] Stream is blind (silent), not relying on it"
      assert [_] = Regex.scan(~r/Stream delivers data again/, log)
      refute log =~ "Stream connected again"
    end

    test "relies on the stream again once it connects after a connection failure",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      # Every poll only asks whether the car is online, until it is asleep.
      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle, {:ok, %TeslaApi.Vehicle{state: "asleep"}}},
        fn -> Process.sleep(10_000) end
      ]

      car = suspend_holding_poll(name, events)

      send(name, {:stream, {:blind, :connection}})
      send(name, {:stream, :connected})
      serve_held_poll(name)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
    end

    test "stays blind to garbled data across a connection failure", %{test: name} do
      me = self()
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        {:ok, online_event(now_ts + 2)},
        {:get_vehicle, held(online_only())},
        {:get_vehicle, online_only()},
        {:get_vehicle_with_state,
         fn ->
           send(me, :vehicle_data)
           {:ok, online_event(now_ts + 3)}
         end},
        fn -> Process.sleep(10_000) end
      ]

      _car = suspend_holding_poll(name, events)

      send(name, {:stream, {:blind, :garbled}})
      send(name, {:stream, {:blind, :connection}})
      send(name, {:stream, :connected})
      serve_held_poll(name)

      assert_receive :vehicle_data
    end

    test "relies on the stream again after the car slept, once blind before", %{test: name} do
      car = sleep_and_wake_suspended(name, :before_sleep)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
    end

    test "relies on the stream again after the car slept, despite a late blind report",
         %{test: name} do
      car = sleep_and_wake_suspended(name, :after_sleep)

      assert_receive {:start_state, ^car, :asleep, [date: _]}
    end
  end

  # Suspends logging and reports the stream blind before the car falls asleep
  # or, late, once it is asleep and the stream stopped. The car then wakes
  # and logging is suspended again. Of the polls since, the first relies on
  # the stream unless the stream is still blind; tagged as the vehicle
  # endpoint, the second poll accepts only that. The caller asserts that the
  # car fell asleep again.
  defp sleep_and_wake_suspended(name, blind_at) when blind_at in [:before_sleep, :after_sleep] do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
    asleep = {:ok, %TeslaApi.Vehicle{state: "asleep"}}
    # The car reports its data as of when it is asked: once it woke, after
    # the asleep state started. Rounded up to the millisecond of a payload
    # timestamp, it cannot lie before that start even within its millisecond.
    reported = fn ->
      ts = DateTime.utc_now() |> DateTime.add(999, :microsecond) |> DateTime.to_unix(:millisecond)
      {:ok, online_event(ts)}
    end

    events = [
      {:ok, online_event(now_ts)},
      {:ok, online_event(now_ts + 1)},
      {:ok, online_event(now_ts + 2)},
      {:get_vehicle, held(asleep)},
      # asleep, the poll finds the car online with vehicle data
      held(reported),
      reported,
      reported,
      {:get_vehicle, online_only()},
      {:get_vehicle, asleep},
      fn -> Process.sleep(10_000) end
    ]

    car = suspend_holding_poll(name, events)

    if blind_at == :before_sleep, do: send(name, {:stream, {:blind, :garbled}})
    :sys.get_state(name)
    serve_held_poll(name)
    assert_receive {:start_state, ^car, :asleep, [date: _]}

    assert_receive :continue?
    if blind_at == :after_sleep, do: send(name, {:stream, {:blind, :connection}})
    :sys.get_state(name)
    serve_held_poll(name)

    assert_receive {:start_state, ^car, :online, date: _}
    assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

    car
  end

  describe "online" do
    test "waits the idle time of the settings before suspending while the stream is blind",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      # Relying on the stream, logging is suspended after 3 min idle: 180 ms
      # on the test clock.
      :ok =
        start_vehicle(name, [{:ok, online_event(now_ts)}],
          settings: %{use_streaming_api: true, suspend_after_idle_min: 999_999}
        )

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      send(name, {:stream, {:blind, :garbled}})

      refute_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}, 500
    end

    test "waits the idle time of the settings once the stream connects after a silence",
         %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        held({:ok, online_event(now_ts + 1)}),
        held({:ok, online_event(now_ts + 2)}),
        fn -> Process.sleep(10_000) end
      ]

      # Relying on the stream, logging is suspended after 3 min idle: 180 ms
      # on the test clock; the stream is silent for suspend_min after 600 ms.
      :ok =
        start_vehicle(name, events,
          settings: %{use_streaming_api: true, suspend_min: 10, suspend_after_idle_min: 999_999}
        )

      assert_receive {:start_state, _car, :online, date: _}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)

      # The connection fails, and the stream outlasts suspend_min unheard.
      assert_receive :continue?
      send(name, {:stream, {:blind, :connection}})
      Process.sleep(700)
      serve_held_poll(name)

      # The poll after it starts before the stream connects again.
      assert_receive :continue?
      send(name, {:stream, :connected})
      :sys.get_state(name)
      serve_held_poll(name)

      refute_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}, 300
    end
  end

  test "resumes logging when starting a drive", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, online_event(now_ts + 1)},
      {:ok, online_event(now_ts + 2)},
      fn -> Process.sleep(10_000) end
    ]

    :ok =
      start_vehicle(name, events, settings: %{suspend_min: 999_999_999})

    assert_receive {:start_state, car, :online, date: _}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

    stream(name, %{
      shift_state: "P",
      speed: 0,
      power: 0,
      elevation: 50,
      time: DateTime.add(now, 3, :millisecond)
    })

    assert_receive {:pubsub,
                    {:broadcast, _, _,
                     %Summary{state: :suspended, shift_state: "P", elevation: 50}}}

    refute_receive _

    stream(name, %{
      shift_state: "D",
      speed: 50,
      power: 5,
      elevation: 50,
      time: DateTime.add(now, 3, :millisecond)
    })

    assert_receive {:start_drive, ^car, drive_start}
    assert_receive {:insert_position, _drive, %{date: ^drive_start} = position}

    assert_receive {:pubsub,
                    {:broadcast, _, _, %Summary{state: :driving, speed: 80, elevation: 50}}}

    assert position == %{
             latitude: 42.1,
             longitude: 42.0,
             speed: 80,
             battery_level: 60,
             date: DateTime.add(now, 3, :millisecond),
             elevation: 50,
             odometer: 1609.344,
             power: 5
           }

    refute_receive _
  end

  test "resumes logging when starting to charge", %{test: name} do
    now = DateTime.utc_now()
    now_ts = DateTime.to_unix(now, :millisecond)

    events = [
      {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
      {:ok, online_event(now_ts + 1, drive_state: %{timestamp: now_ts + 1})},
      {:ok, online_event(now_ts + 2, drive_state: %{timestamp: now_ts + 2})},
      held({:ok, charging_event(now_ts + 3, "Charging", 0.0)}),
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    assert_receive {:start_state, car, :online, date: _}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}

    stream(name, %{shift_state: nil, power: -5, time: DateTime.add(now, 2, :millisecond)})
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, power: -5}}}
    assert_receive :continue?
    send(:"api_#{name}", :continue)

    assert_receive {:find_address, %{latitude: +0.0}, checked_out?: false}, 1000

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0}, charge_start,
                    [address_id: 1]}

    assert_receive {:insert_charge, _cproc, %{date: ^charge_start, charge_energy_added: +0.0}}
    assert_receive {:"$websockex_cast", :disconnect}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging}}}

    refute_receive _
  end

  describe "updating" do
    test "disconnects stream", %{test: name} do
      now = DateTime.utc_now()
      now_ts = DateTime.to_unix(now, :millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts, drive_state: %{timestamp: now_ts})},
        {:ok, update_event(now_ts + 10, "installing", "2019.8.4 530d1d3")},
        fn -> Process.sleep(10_000) end
      ]

      :ok = start_vehicle(name, events)

      assert_receive {:start_state, car_id, :online, date: _}
      assert_receive {:insert_position, ^car_id, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert_receive {:start_update, ^car_id, date: _}
      assert_receive {:"$websockex_cast", :disconnect}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :updating}}}

      # A frame while updating is shown, the state machine ignores it
      stream(name, %{time: DateTime.utc_now()})

      assert_receive {:pubsub,
                      {:broadcast, _, _,
                       %Summary{state: :updating, latitude: 42.1, elevation: 10}}}

      refute_receive _
    end
  end

  describe "offline" do
    test "fetch state when stream get :vehicle_offline", %{test: name} do
      now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

      events = [
        {:ok, online_event(now_ts)},
        {:ok, online_event(now_ts + 1)},
        fn -> Process.sleep(10_000) end
      ]

      :ok =
        start_vehicle(name, events,
          settings: %{use_streaming_api: true, suspend_min: 999_999_999}
        )

      assert_receive {:start_state, car, :online, date: _}
      assert_receive {:insert_position, ^car, %{}}
      assert_receive {ApiMock, {:stream, _eid, func}} when is_function(func)
      assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

      assert capture_log(@log_opts, fn ->
               send(name, {:stream, :vehicle_offline})
               refute_receive _
             end) =~ "Stream reports vehicle as offline, fetching vehicle state ..."
    end
  end
end
