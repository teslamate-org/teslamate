defmodule TeslaMate.LogOpenSessionsTest do
  use TeslaMate.DataCase, async: true

  alias TeslaMate.Log.{Charge, ChargingProcess, Drive, Position}
  alias TeslaMate.{Log, Repo}

  @date_limit ~U[2018-03-01 00:00:00.000000Z]

  describe "delete_open_sessions_before/2" do
    test "deletes the open sessions dated before the limit with their rows" do
      car = car_fixture()

      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      cproc = open_charging_process(car, [~U[2018-01-02 10:00:00Z], ~U[2018-01-02 10:05:00Z]])
      unrelated_position = position(car, ~U[2018-01-01 09:00:00Z])

      assert {:ok, removed} = Log.delete_open_sessions_before(car, @date_limit)

      assert Enum.sort(removed) ==
               Enum.sort([{:drive, drive.id, 2}, {:charging_process, cproc.id, 2}])

      assert Repo.get(Drive, drive.id) == nil
      assert Repo.all(from p in Position, where: p.drive_id == ^drive.id) == []
      assert Repo.get(ChargingProcess, cproc.id) == nil
      assert Repo.get(Position, cproc.position_id) == nil
      assert Repo.all(from c in Charge, where: c.charging_process_id == ^cproc.id) == []
      assert Repo.get(Position, unrelated_position.id)
    end

    test "deletes an open charging process but keeps its position if the position belongs to a drive" do
      car = car_fixture()
      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      {:ok, drive} = Log.update_drive(drive, %{end_date: ~U[2018-01-01 10:05:00Z]})
      cproc = charging_process_at_drive_end(car, drive, [~U[2018-01-01 10:06:00Z]])

      assert {:ok, [{:charging_process, cproc.id, 1}]} ==
               Log.delete_open_sessions_before(car, @date_limit)

      assert Repo.get(ChargingProcess, cproc.id) == nil
      assert %Position{drive_id: drive_id} = Repo.get(Position, cproc.position_id)
      assert drive_id == drive.id
      assert Repo.get(Drive, drive.id)
    end

    test "keeps sessions that are closed, not dated before the limit or of another car" do
      car = car_fixture()
      other_car = car_fixture(eid: 43, vid: 43, vin: "yyyyy")

      closed = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      {:ok, closed} = Log.update_drive(closed, %{end_date: ~U[2018-01-01 10:05:00Z]})

      native_drive = open_drive(car, [~U[2018-03-01 10:00:00Z]])
      straddling_drive = open_drive(car, [~U[2018-02-28 23:59:00Z], ~U[2018-03-01 00:00:00Z]])
      empty_drive = open_drive(car, [])
      native_cproc = open_charging_process(car, [~U[2018-03-02 10:00:00Z]])
      other_drive = open_drive(other_car, [~U[2018-01-01 10:00:00Z]])

      assert {:ok, []} = Log.delete_open_sessions_before(car, @date_limit)

      for %Drive{id: id} <- [closed, native_drive, straddling_drive, empty_drive, other_drive] do
        assert Repo.get(Drive, id)
      end

      assert Repo.get(ChargingProcess, native_cproc.id)

      assert Repo.aggregate(from(p in Position, where: p.drive_id == ^native_drive.id), :count) ==
               1
    end

    test "deletes every open session of the car without a limit" do
      car = car_fixture()

      drive = open_drive(car, [~U[2018-03-01 10:00:00Z]])
      empty_drive = open_drive(car, [])
      cproc = open_charging_process(car, [])

      assert {:ok, removed} = Log.delete_open_sessions_before(car, nil)

      assert Enum.sort(removed) ==
               Enum.sort([
                 {:drive, drive.id, 1},
                 {:drive, empty_drive.id, 0},
                 {:charging_process, cproc.id, 0}
               ])

      assert Repo.all(Drive) == []
      assert Repo.all(ChargingProcess) == []
      assert Repo.all(Position) == []
    end
  end

  describe "list_open_sessions_before/2" do
    test "lists the open sessions dated before the limit, drives first" do
      car = car_fixture()
      other_car = car_fixture(eid: 43, vid: 43, vin: "yyyyy")

      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      cproc = open_charging_process(car, [~U[2018-01-02 10:00:00Z]])
      later_drive = open_drive(car, [~U[2018-01-03 10:00:00Z]])

      closed = open_drive(car, [~U[2018-01-01 11:00:00Z], ~U[2018-01-01 11:05:00Z]])
      {:ok, _closed} = Log.update_drive(closed, %{end_date: ~U[2018-01-01 11:05:00Z]})

      _native_drive = open_drive(car, [~U[2018-03-01 10:00:00Z]])
      _straddling_drive = open_drive(car, [~U[2018-02-28 23:59:00Z], ~U[2018-03-01 00:00:00Z]])
      _empty_drive = open_drive(car, [])
      _native_cproc = open_charging_process(car, [~U[2018-03-02 10:00:00Z]])
      _other_drive = open_drive(other_car, [~U[2018-01-01 10:00:00Z]])

      assert [%Drive{id: drive_id}, %Drive{id: later_drive_id}, %ChargingProcess{id: cproc_id}] =
               Log.list_open_sessions_before(car, @date_limit)

      assert {drive_id, later_drive_id, cproc_id} == {drive.id, later_drive.id, cproc.id}
    end

    test "lists every open session of the car without a limit" do
      car = car_fixture()

      drive = open_drive(car, [~U[2018-03-01 10:00:00Z]])
      empty_drive = open_drive(car, [])
      cproc = open_charging_process(car, [])

      assert Enum.map(Log.list_open_sessions_before(car, nil), & &1.id) ==
               [drive.id, empty_drive.id, cproc.id]
    end
  end

  describe "delete_open_session/1" do
    test "deletes an open drive with its positions" do
      car = car_fixture()
      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      other = open_drive(car, [~U[2018-01-01 11:00:00Z]])

      assert {:ok, {:drive, drive.id, 2}} == Log.delete_open_session(drive)

      assert Repo.get(Drive, drive.id) == nil
      assert Repo.all(from p in Position, where: p.drive_id == ^drive.id) == []
      assert Repo.get(Drive, other.id)
    end

    test "deletes an open charging process with its charges and its position" do
      car = car_fixture()
      cproc = open_charging_process(car, [~U[2018-01-02 10:00:00Z], ~U[2018-01-02 10:05:00Z]])

      assert {:ok, {:charging_process, cproc.id, 2}} == Log.delete_open_session(cproc)

      assert Repo.get(ChargingProcess, cproc.id) == nil
      assert Repo.get(Position, cproc.position_id) == nil
      assert Repo.all(from c in Charge, where: c.charging_process_id == ^cproc.id) == []
    end

    # A charging process can reference a position that belongs to a drive.
    # Deleting the charging process leaves that position with the drive.
    test "deletes an open charging process but keeps its position if the position belongs to a drive" do
      car = car_fixture()
      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      {:ok, drive} = Log.update_drive(drive, %{end_date: ~U[2018-01-01 10:05:00Z]})
      cproc = charging_process_at_drive_end(car, drive, [~U[2018-01-01 10:06:00Z]])

      assert {:ok, {:charging_process, cproc.id, 1}} == Log.delete_open_session(cproc)

      assert Repo.get(ChargingProcess, cproc.id) == nil
      assert %Position{drive_id: drive_id} = Repo.get(Position, cproc.position_id)
      assert drive_id == drive.id
      assert Repo.aggregate(from(p in Position, where: p.drive_id == ^drive.id), :count) == 2
    end

    test "keeps a session that is closed" do
      car = car_fixture()

      drive = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      {:ok, _closed} = Log.update_drive(drive, %{end_date: ~U[2018-01-01 10:05:00Z]})

      cproc = open_charging_process(car, [~U[2018-01-02 10:00:00Z]])

      {:ok, _closed} =
        Log.update_charging_process(cproc, %{end_date: ~U[2018-01-02 10:00:00Z]})

      assert {:ok, nil} == Log.delete_open_session(drive)
      assert {:ok, nil} == Log.delete_open_session(cproc)

      assert Repo.aggregate(from(p in Position, where: p.drive_id == ^drive.id), :count) == 2

      assert Repo.aggregate(from(c in Charge, where: c.charging_process_id == ^cproc.id), :count) ==
               1
    end
  end

  defp car_fixture(attrs \\ []) do
    {:ok, car} =
      attrs
      |> Enum.into(%{eid: 42, model: "M3", vid: 42, vin: "xxxxx"})
      |> Log.create_car()

    car
  end

  # Each session is dated with its first row. One without any rows gets a
  # start_date before the limit: only its rows date it, so it is kept all the
  # same.
  defp open_drive(car, dates) do
    {:ok, drive} = Log.start_drive(car, List.first(dates, ~U[2018-01-01 00:00:00Z]))

    for date <- dates do
      {:ok, _} = Log.insert_position(drive, %{date: date, latitude: 0.0, longitude: 0.0})
    end

    drive
  end

  defp open_charging_process(car, dates) do
    {:ok, cproc} =
      Log.start_charging_process(
        car,
        %{date: List.first(dates, ~U[2018-01-01 00:00:00Z]), latitude: 0.0, longitude: 0.0},
        List.first(dates, ~U[2018-01-01 00:00:00Z])
      )

    for date <- dates do
      {:ok, _} =
        Log.insert_charge(cproc, %{
          date: date,
          charge_energy_added: 0.5,
          charger_power: 11,
          ideal_battery_range_km: 250
        })
    end

    cproc
  end

  # Starts a charging process that references the drive's last position.
  defp charging_process_at_drive_end(car, %Drive{id: drive_id}, dates) do
    last_position =
      from(p in Position, where: p.drive_id == ^drive_id, order_by: [desc: :date], limit: 1)
      |> Repo.one!()

    {:ok, cproc} = Log.start_charging_process(car, last_position, List.first(dates))

    for date <- dates do
      {:ok, _} =
        Log.insert_charge(cproc, %{
          date: date,
          charge_energy_added: 0.5,
          charger_power: 11,
          ideal_battery_range_km: 250
        })
    end

    cproc
  end

  defp position(car, date) do
    {:ok, position} = Log.insert_position(car, %{date: date, latitude: 0.0, longitude: 0.0})
    position
  end
end
