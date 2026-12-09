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

    test "keeps sessions that are closed, not dated before the limit or of another car" do
      car = car_fixture()
      other_car = car_fixture(eid: 43, vid: 43, vin: "yyyyy")

      closed = open_drive(car, [~U[2018-01-01 10:00:00Z], ~U[2018-01-01 10:05:00Z]])
      {:ok, closed} = Log.update_drive(closed, %{end_date: ~U[2018-01-01 10:05:00Z]})

      native_drive = open_drive(car, [~U[2018-03-01 10:00:00Z]])
      straddling_drive = open_drive(car, [~U[2018-02-28 23:59:00Z], ~U[2018-03-01 00:00:00Z]])
      {:ok, empty_drive} = Log.start_drive(car)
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
      {:ok, empty_drive} = Log.start_drive(car)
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

  defp car_fixture(attrs \\ []) do
    {:ok, car} =
      attrs
      |> Enum.into(%{eid: 42, model: "M3", vid: 42, vin: "xxxxx"})
      |> Log.create_car()

    car
  end

  defp open_drive(car, dates) do
    {:ok, drive} = Log.start_drive(car)

    for date <- dates do
      {:ok, _} = Log.insert_position(drive, %{date: date, latitude: 0.0, longitude: 0.0})
    end

    drive
  end

  defp open_charging_process(car, dates) do
    {:ok, cproc} =
      Log.start_charging_process(car, %{
        date: List.first(dates, ~U[2018-01-01 00:00:00Z]),
        latitude: 0.0,
        longitude: 0.0
      })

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
