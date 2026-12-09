defmodule TeslaMate.Vehicles.Vehicle.SuspendLoggingTest do
  use TeslaMate.VehicleCase, async: false

  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMate.Vehicles.Vehicle

  test "immediately returns :ok if asleep", %{test: name} do
    events = [
      {:ok, %TeslaApi.Vehicle{state: "asleep"}}
    ]

    :ok = start_vehicle(name, events)
    assert_receive {:start_state, _, :asleep, [date: _]}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :asleep}}}

    assert :ok = Vehicle.suspend_logging(name)
    refute_receive _
  end

  test "immediately returns :ok if offline", %{test: name} do
    events = [
      {:ok, %TeslaApi.Vehicle{state: "offline"}}
    ]

    :ok = start_vehicle(name, events)
    assert_receive {:start_state, _, :offline, [date: _]}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :offline}}}

    assert :ok = Vehicle.suspend_logging(name)
    refute_receive _
  end

  test "immediately returns :ok if already suspending", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)}
    ]

    :ok = start_vehicle(name, events)
    assert_receive {:start_state, car, :online, date: _}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended}}}
    assert :ok = Vehicle.suspend_logging(name)

    refute_receive _
  end

  test "cannot be suspended if vehicle is preconditioning", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        climate_state: %{is_preconditioning: true}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :preconditioning} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if user is present", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{is_user_present: true, car_version: ""}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :user_present} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if a download is in progress", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{
          software_update: %TeslaApi.Vehicle.State.VehicleState.SoftwareUpdate{
            status: "downloading",
            download_perc: 10
          },
          car_version: ""
        }
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :downloading_update} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if sentry mode is active", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{sentry_mode: true, car_version: ""}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :sentry_mode} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if vehicle is unlocked", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{locked: false, car_version: ""}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok =
      start_vehicle(name, events, settings: %{use_streaming_api: false, req_not_unlocked: true})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :unlocked} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if any of the doors are open", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{df: 0, dr: 0, pf: 1, pr: 0, car_version: ""}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok =
      start_vehicle(name, events, settings: %{use_streaming_api: false, req_not_unlocked: true})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :doors_open} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if the rear or front trunk is open", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{rt: 1, ft: 1, car_version: ""}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok =
      start_vehicle(name, events, settings: %{use_streaming_api: false, req_not_unlocked: true})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :trunk_open} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if shift_state is D", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, shift_state: "D", latitude: 0.0, longitude: 0.0}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})
    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :vehicle_not_parked} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if shift_state is R", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, shift_state: "R", latitude: 0.0, longitude: 0.0}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})
    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :vehicle_not_parked} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if shift_state is N", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    not_suspendable =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, shift_state: "N", latitude: 0.0, longitude: 0.0}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, not_suspendable}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})
    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :vehicle_not_parked} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended while driving", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, drive_event(now_ts, "D", 0)}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})
    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :vehicle_not_parked} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended while updating", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, update_event(now_ts, "installing", "2019.8.4 530d1d3")}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    start_date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^start_date}
    assert_receive {:start_update, _car, date: ^start_date}

    assert {:error, :update_in_progress} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended while charing is not complete", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, charging_event(now_ts, "Charging", 1.5)}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, _, :online, date: ^date}

    assert {:error, :charging_in_progress} = Vehicle.suspend_logging(name)
  end

  test "cannot be suspended if the data is incomplete", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, online_event(now_ts + 1)},
      {:ok, %TeslaApi.Vehicle{state: "online"}}
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})
    assert_receive {:start_state, _, :online, date: _}

    assert {:error, :gateway_error} = Vehicle.suspend_logging(name)
  end

  test "suspends when charging is complete", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)},
      {:ok, charging_event(now_ts, "Charging", 1.5)},
      {:ok, charging_event(now_ts + 1, "Complete", 1.5)},
      {:ok, charging_event(now_ts + 2, "Complete", 1.5)},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events)

    d0 = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^d0}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s0}}}

    assert_receive {:find_address, %{latitude: +0.0, longitude: +0.0}, checked_out?: false}

    assert_receive {:start_charging_process, ^car, %{latitude: +0.0, longitude: +0.0},
                    charge_start, [address_id: 1]}

    assert_receive {:"$websockex_cast", :disconnect}
    assert_receive {:insert_charge, cproc, %{date: ^charge_start, charge_energy_added: 1.5}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :charging, since: s1}}}
    # The Charging payload carries the online payload's timestamp: same state start time.
    assert s1 == s0

    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:insert_charge, ^cproc, %{date: _, charge_energy_added: 1.5}}
    assert_receive {:complete_charging_process, ^cproc}

    d1 = DateTime.from_unix!(now_ts + 1, :millisecond)
    assert_receive {:start_state, ^car, :online, date: ^d1}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s2}}}
    assert s2 == d1

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended, since: s3}}}
    assert_receive {:insert_position, ^car, %{}}
    assert DateTime.diff(s2, s3, :nanosecond) < 0

    refute_receive _
  end

  test "is suspendable when idling", %{test: name} do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    events = [
      {:ok, online_event(now_ts)}
    ]

    :ok = start_vehicle(name, events)

    assert_receive {:start_state, car, :online, date: _}
    assert_receive {ApiMock, {:stream, 1000, _}}
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :online, since: s0}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{state: :suspended, since: s1}}}
    assert_receive {:insert_position, ^car, %{}}
    # The suspend's strict fetch is served the online payload again: same state start time.
    assert s1 == s0

    refute_receive _
  end

  test "detects if vehicle was locked", %{
    test: name
  } do
    now_ts = DateTime.utc_now() |> DateTime.to_unix(:millisecond)

    unlocked =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{locked: false, car_version: ""}
      )

    locked =
      online_event(now_ts,
        drive_state: %{timestamp: now_ts, latitude: 0.0, longitude: 0.0},
        vehicle_state: %{locked: true}
      )

    events = [
      {:ok, online_event(now_ts - 1)},
      {:ok, unlocked},
      {:ok, unlocked},
      {:ok, locked},
      fn -> Process.sleep(10_000) end
    ]

    :ok = start_vehicle(name, events, settings: %{use_streaming_api: false})

    date = DateTime.from_unix!(now_ts, :millisecond)
    assert_receive {:start_state, car, :online, date: ^date}
    assert_receive {:insert_position, ^car, %{}}

    assert {:error, :unlocked} = Vehicle.suspend_logging(name)
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{locked: false, state: :online}}}

    assert :ok = Vehicle.suspend_logging(name)
    assert_receive {:insert_position, ^car, %{}}
    assert_receive {:pubsub, {:broadcast, _, _, %Summary{locked: true, state: :suspended}}}

    refute_receive _
  end
end
