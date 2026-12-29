defmodule TeslaMate.ImportTest do
  use TeslaMate.DataCase

  alias TeslaMate.Log.{Car, Drive, ChargingProcess, Position, State, Update}
  alias TeslaMate.{Repo, Log, Repair}
  alias TeslaMate.Vehicles.Vehicle

  alias TeslaMate.Import

  alias TeslaMate.Import.{
    Checkpoint,
    FileCheckpoint,
    RejectedRow,
    Rejection,
    RejectionReport,
    Run,
    Status
  }

  import TestHelper, only: [decimal: 1]
  import Mock

  @dir "./test/fixtures/import"

  setup do
    [pid: self()]
  end

  test "logs drives, charges, states and updates", %{pid: pid} do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/01_complete"})

    assert %Import.Status{files: [f0, f1], message: nil, state: :idle} = Import.get_status()
    assert f0 == %{complete: false, date: [2016, 6], path: "#{@dir}/01_complete/TeslaFi62016.csv"}
    assert f1 == %{complete: false, date: [2016, 7], path: "#{@dir}/01_complete/TeslaFi72016.csv"}

    with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
      assert :ok = Import.subscribe()
      assert :ok = Import.run("America/Los_Angeles")

      for {f0, f1} <- [{false, false}, {false, false}, {true, false}, {true, true}] do
        assert_receive %Status{files: [%{complete: ^f0}, %{complete: ^f1}], state: :running}, 3000
      end

      assert_receive %Status{
                       files: [
                         %{complete: true, date: [2016, 6]},
                         %{complete: true, date: [2016, 7]}
                       ],
                       state: :complete
                     },
                     1000

      assert_receive :trigger_run
      assert_receive :trigger_run
      assert_receive :trigger_run

      refute_receive _
    end

    assert [
             %Car{
               id: car_id,
               name: "82420",
               eid: _random,
               vid: 1_111_111_111,
               vin: "1YYSA1YYYFF08YYYY",
               efficiency: nil,
               model: nil,
               trim_badging: nil,
               settings_id: _
             }
           ] = all(Car)

    assert [
             %Drive{
               car_id: ^car_id,
               distance: 1.2049430000006396,
               duration_min: 3,
               start_date: ~U[2016-06-26 18:12:28.000000Z],
               end_date: ~U[2016-06-26 18:15:28.000000Z],
               start_address_id: nil,
               end_address_id: nil,
               start_geofence_id: nil,
               end_geofence_id: nil,
               start_ideal_range_km: decimal(311.73),
               end_ideal_range_km: decimal(311.73),
               start_km: 22414.090164,
               end_km: 22415.295107,
               start_position_id: _,
               end_position_id: _,
               start_rated_range_km: decimal(247.24),
               end_rated_range_km: decimal(247.24),
               inside_temp_avg: decimal(26.5),
               outside_temp_avg: decimal(19.3),
               power_max: nil,
               power_min: nil,
               speed_max: 55
             },
             %Drive{
               car_id: ^car_id,
               distance: 4.962514999999257,
               duration_min: 12,
               start_date: ~U[2016-06-26 19:22:28.000000Z],
               end_date: ~U[2016-06-26 19:34:09.000000Z],
               start_address_id: nil,
               end_address_id: nil,
               start_geofence_id: nil,
               end_geofence_id: nil,
               start_km: 22415.344102,
               end_km: 22420.306617,
               start_position_id: _,
               end_position_id: _,
               start_rated_range_km: decimal(246.07),
               end_rated_range_km: decimal(239.05),
               start_ideal_range_km: decimal(310.27),
               end_ideal_range_km: decimal(301.41),
               inside_temp_avg: decimal(28.8),
               outside_temp_avg: decimal(20.1),
               power_max: nil,
               power_min: nil,
               speed_max: 58
             }
           ] = all(Drive)

    assert [
             %ChargingProcess{
               car_id: ^car_id,
               charge_energy_added: decimal(10.11),
               charge_energy_used: decimal(10.65),
               address_id: nil,
               cost: nil,
               duration_min: 70,
               start_battery_level: 57,
               end_battery_level: 70,
               start_date: ~U[2016-06-26 23:04:32.000000Z],
               end_date: ~U[2016-06-27 00:14:32.000000Z],
               start_ideal_range_km: decimal(298.44),
               end_ideal_range_km: decimal(369.17),
               start_rated_range_km: decimal(236.69),
               end_rated_range_km: decimal(292.79),
               geofence_id: nil,
               outside_temp_avg: decimal(23.5)
             }
           ] = all(ChargingProcess)

    assert [
             %Update{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 14:58:31.000000Z],
               end_date: ~U[2016-06-26 14:58:31.000000Z],
               version: "2.20.30"
             }
           ] = all(Update)

    assert [
             %State{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 14:58:31.000000Z],
               end_date: ~U[2016-07-01 07:24:34.000000Z],
               state: :online
             },
             %State{
               car_id: ^car_id,
               start_date: ~U[2016-07-01 07:24:34.000000Z],
               end_date: nil,
               state: :asleep
             }
           ] = all(State)
  end

  test "handles overlap", %{pid: pid} do
    {:ok, %Car{id: car_id} = car} =
      Log.create_car(%{
        name: "82420",
        eid: 42,
        vid: 1_111_111_111,
        vin: "1YYSA1YYYFF08YYYY"
      })

    {:ok, _} = Log.start_state(car, :asleep, date: ~U[2016-06-26 19:22:28.000000Z])
    {:ok, _} = Log.start_state(car, :online, date: ~U[2016-06-26 20:00:10.000000Z])

    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/01_complete"})

    assert %Import.Status{files: [f0, f1], message: nil, state: :idle} = Import.get_status()
    assert f0 == %{complete: false, date: [2016, 6], path: "#{@dir}/01_complete/TeslaFi62016.csv"}
    assert f1 == %{complete: false, date: [2016, 7], path: "#{@dir}/01_complete/TeslaFi72016.csv"}

    with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
      assert :ok = Import.subscribe()
      assert :ok = Import.run("America/Los_Angeles")

      for {f0, f1} <- [{false, false}, {false, false}, {true, false}] do
        assert_receive %Status{files: [%{complete: ^f0}, %{complete: ^f1}], state: :running}, 3000
      end

      assert_receive %Status{
                       files: [
                         %{complete: true, date: [2016, 6]},
                         %{complete: false, date: [2016, 7]}
                       ],
                       state: :complete
                     },
                     1000

      assert_receive :trigger_run
      assert_receive :trigger_run

      refute_receive _
    end

    # The import stops at row 268 (12:22:28 local time), the start of the
    # earliest TeslaMate state, and reports it apart from the rejected rows:
    # that row and all following rows are not imported.
    assert %Status{
             rejected_rows: 0,
             rejection_examples: [],
             date_limit_row: %RejectedRow{
               file: "TeslaFi62016.csv",
               row: 268,
               reason: :date_limit_reached
             }
           } = Import.get_status()

    assert [
             %Drive{
               car_id: ^car_id,
               duration_min: 3,
               start_date: ~U[2016-06-26 18:12:28.000000Z],
               end_date: ~U[2016-06-26 18:15:28.000000Z]
             }
           ] = all(Drive)

    assert [] = all(ChargingProcess)

    assert [
             %Update{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 14:58:31.000000Z],
               end_date: ~U[2016-06-26 14:58:31.000000Z],
               version: "2.20.30"
             }
           ] = all(Update)

    assert [
             %State{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 19:22:28.000000Z],
               end_date: ~U[2016-06-26 20:00:10.000000Z],
               state: :asleep
             },
             %State{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 20:00:10.000000Z],
               end_date: nil,
               state: :online
             },
             %State{
               car_id: ^car_id,
               start_date: ~U[2016-06-26 14:58:31.000000Z],
               end_date: ~U[2016-06-26 19:22:28.000000Z],
               state: :online
             }
           ] = all(State)
  end

  describe "uses the locale time zone" do
    test "America/Los_Angeles", %{pid: pid} do
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/02_timezone"})

      assert %Import.Status{files: [f], message: nil, state: :idle} = Import.get_status()

      assert f == %{
               complete: false,
               date: [2019, 9],
               path: "#{@dir}/02_timezone/TeslaFi92019.csv"
             }

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
        assert :ok = Import.subscribe()
        assert :ok = Import.run("America/Los_Angeles")

        assert_receive %Status{files: [%{complete: false}], state: :running}, 3000
        assert_receive %Status{files: [%{complete: false}], state: :running}, 3000
        assert_receive %Status{files: [%{complete: true}], state: :running}, 3000
        assert_receive %Status{files: [%{complete: true}], state: :complete}, 3000

        assert_receive :trigger_run
        assert_receive :trigger_run

        refute_receive _
      end

      assert [
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 10:18:11.000000Z],
                 end_date: ~U[2019-09-01 15:54:12.000000Z],
                 state: :asleep
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 15:54:12.000000Z],
                 end_date: ~U[2019-09-01 22:48:12.000000Z],
                 state: :online
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 22:48:12.000000Z],
                 end_date: ~U[2019-09-01 23:33:12.000000Z],
                 state: :asleep
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 23:33:12.000000Z],
                 end_date: nil,
                 state: :online
               }
             ] = all(State)

      assert [] = all(Drive)
      assert [] = all(ChargingProcess)
    end

    test "Europe/Berlin", %{pid: pid} do
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/02_timezone"})

      assert %Import.Status{files: [f], message: nil, state: :idle} = Import.get_status()

      assert f == %{
               complete: false,
               date: [2019, 9],
               path: "#{@dir}/02_timezone/TeslaFi92019.csv"
             }

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
        assert :ok = Import.subscribe()
        assert :ok = Import.run("Europe/Berlin")

        assert_receive %Status{files: [%{complete: false}], state: :running}, 1000
        assert_receive %Status{files: [%{complete: false}], state: :running}, 1000
        assert_receive %Status{files: [%{complete: true}], state: :running}, 10000
        assert_receive %Status{files: [%{complete: true}], state: :complete}, 1000

        assert_receive :trigger_run
        assert_receive :trigger_run

        refute_receive _
      end

      assert [
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 01:18:11.000000Z],
                 end_date: ~U[2019-09-01 06:54:12.000000Z],
                 state: :asleep
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 06:54:12.000000Z],
                 end_date: ~U[2019-09-01 13:48:12.000000Z],
                 state: :online
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 13:48:12.000000Z],
                 end_date: ~U[2019-09-01 14:33:12.000000Z],
                 state: :asleep
               },
               %State{
                 car_id: car_id,
                 start_date: ~U[2019-09-01 14:33:12.000000Z],
                 end_date: nil,
                 state: :online
               }
             ] = all(State)

      assert [] = all(Drive)
      assert [] = all(ChargingProcess)
    end

    test "DST change", %{pid: pid} do
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/05_dst"})

      assert %Import.Status{files: [f], message: nil, state: :idle} = Import.get_status()

      assert f == %{
               complete: false,
               date: [2019, 10],
               path: "#{@dir}/05_dst/TeslaFi102019.csv"
             }

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
        assert :ok = Import.subscribe()
        assert :ok = Import.run("Europe/Berlin")

        assert_receive %Status{files: [%{complete: false}], state: :running}, 1000
        assert_receive %Status{files: [%{complete: false}], state: :running}, 1000
        assert_receive %Status{files: [%{complete: true}], state: :running}, 10000
        assert_receive %Status{files: [%{complete: true}], state: :complete}, 1000

        assert_receive :trigger_run
        assert_receive :trigger_run

        refute_receive _
      end

      assert [
               %TeslaMate.Log.State{
                 car_id: car_id,
                 start_date: ~U[2019-10-26 23:30:40.000000Z],
                 end_date: ~U[2019-10-27 02:13:46.000000Z],
                 state: :asleep
               },
               %TeslaMate.Log.State{
                 car_id: car_id,
                 start_date: ~U[2019-10-27 02:13:46.000000Z],
                 end_date: nil,
                 state: :online
               }
             ] = all(State)

      assert [] = all(Drive)
      assert [] = all(ChargingProcess)
    end
  end

  test "car war permanently unreachable", %{pid: pid} do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/03_empty"})

    assert %Import.Status{files: [f0, f1], message: nil, state: :idle} = Import.get_status()
    assert f0 == %{complete: false, date: [2018, 5], path: "#{@dir}/03_empty/TeslaFi52018.csv"}
    assert f1 == %{complete: false, date: [2018, 6], path: "#{@dir}/03_empty/TeslaFi62018.csv"}

    with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
      assert :ok = Import.subscribe()
      assert :ok = Import.run("Europe/Berlin")

      {t, f} = {true, false}
      assert_receive %Status{files: [%{complete: ^f}, %{complete: ^f}], state: :running}, 1500
      assert_receive %Status{files: [%{complete: ^f}, %{complete: ^f}], state: :running}, 1500
      assert_receive %Status{files: [%{complete: ^t}, %{complete: ^f}], state: :running}, 1500
      assert_receive %Status{files: [%{complete: ^t}, %{complete: ^t}], state: :running}, 1500
      assert_receive %Status{files: [%{complete: ^t}, %{complete: ^t}], state: :complete}, 1500

      assert_receive :trigger_run
      assert_receive :trigger_run
      assert_receive :trigger_run

      refute_receive _
    end

    assert [
             %State{
               car_id: car_id,
               end_date: ~U[2018-06-01 05:24:13.000000Z],
               start_date: ~U[2018-04-30 22:00:14.000000Z],
               state: :asleep
             },
             %State{
               car_id: car_id,
               start_date: ~U[2018-06-01 05:24:13.000000Z],
               end_date: ~U[2018-06-01 05:26:13.000000Z],
               state: :offline
             },
             %State{
               car_id: car_id,
               start_date: ~U[2018-06-01 05:26:13.000000Z],
               end_date: nil,
               state: :online
             }
           ] = all(State)

    assert [] = all(Drive)
    assert [] = all(ChargingProcess)
  end

  @tag :capture_log
  test "detects if file contains data for more than one car", %{pid: pid} do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/06_two_cars"})

    assert %Import.Status{files: [f0], message: nil, state: :idle} = Import.get_status()
    assert f0 == %{complete: false, date: [2020, 6], path: "#{@dir}/06_two_cars/TeslaFi62020.csv"}

    with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
      assert :ok = Import.subscribe()
      assert :ok = Import.run("America/New_York")

      assert_receive %Status{files: [%{complete: false}], state: :running}, 1500
      assert_receive %Status{files: [%{complete: false}], state: :running}, 1500

      assert_receive %Status{
                       files: [%{complete: false}],
                       state: :error,
                       message: :vehicle_changed
                     },
                     1500

      refute Process.whereis(:"api_Car-A")
      refute Process.whereis(:"import_Car-A")

      refute_receive _
    end

    assert [] = all(State)
  end

  @tag :capture_log
  test "accepts newer teslafi format where vin and id may not be defined", %{pid: pid} do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/07_alternative_variant"})

    assert %Import.Status{files: [f], message: nil, state: :idle} = Import.get_status()

    assert f == %{
             complete: false,
             date: [2023, 11],
             path: "#{@dir}/07_alternative_variant/112023.csv"
           }

    with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, pid) end do
      assert :ok = Import.subscribe()
      assert :ok = Import.run("America/Los_Angeles")

      assert_receive %Status{files: [%{complete: false}], state: :running}, 3000
      assert_receive %Status{files: [%{complete: false}], state: :running}, 3000
      assert_receive %Status{files: [%{complete: true}], state: :running}, 3000
      assert_receive %Status{files: [%{complete: true}], state: :complete}, 3000

      assert_receive :trigger_run
      assert_receive :trigger_run

      refute_receive _
    end
  end

  @tag :capture_log
  test "continues after a malformed row and reports it once", %{pid: _pid} do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/08_resilient"})

    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run("Etc/UTC")

      TestHelper.eventually(
        fn ->
          assert %Status{
                   state: :complete,
                   rejected_rows: 1,
                   rejection_examples: [
                     %Import.RejectedRow{
                       file: "TeslaFi12018.csv",
                       row: 3,
                       reason: :invalid_fields,
                       fields: fields
                     }
                   ]
                 } = Import.get_status()

          assert "drive_state.latitude" in fields
          assert "drive_state.longitude" in fields
        end,
        delay: 50,
        attempts: 100
      )
    end

    positions = all(Position)
    assert Enum.any?(positions, &(&1.date == ~U[2018-01-01 10:02:00.000000Z]))
    refute Enum.any?(positions, &(&1.date == ~U[2018-01-01 10:01:00.000000Z]))
    refute inspect(Import.get_status()) =~ "PRIVATE_COORDINATE_SENTINEL"

    assert %Rejection{
             file_name: "TeslaFi12018.csv",
             file_fingerprint: fingerprint,
             row: 3,
             reason: :invalid_fields,
             fields: fields
           } = Repo.one!(Rejection)

    assert byte_size(fingerprint) == 64
    assert "drive_state.latitude" in fields
    assert "drive_state.longitude" in fields
    refute inspect(Repo.one!(Rejection)) =~ "PRIVATE_COORDINATE_SENTINEL"
    refute inspect(Repo.one!(Rejection)) =~ @dir

    assert %FileCheckpoint{
             file_name: "TeslaFi12018.csv",
             file_fingerprint: ^fingerprint
           } = Repo.one!(FileCheckpoint)
  end

  @tag :capture_log
  test "reports deterministic row errors when no complete vehicle row remains", %{
    pid: _pid
  } do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/04_error"})

    assert %Import.Status{files: [_, _, _], message: nil, state: :idle} = Import.get_status()

    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run("Europe/Berlin")

      TestHelper.eventually(
        fn ->
          assert %Status{
                   files: [
                     %{complete: false},
                     %{complete: false},
                     %{complete: false}
                   ],
                   state: :error,
                   message: :vehicle_data_incomplete,
                   rejected_rows: 4,
                   rejection_examples: examples
                 } = Import.get_status()

          assert length(examples) == 4
          assert Enum.map(examples, & &1.row) == [2, 3, 4, 5]
          assert Process.alive?(Process.whereis(Import))
        end,
        delay: 50,
        attempts: 100
      )
    end
  end

  test "tracks completion by file identity when dates match" do
    first = "/import/012018.csv"
    second = "/import/TeslaFi12018.csv"

    data = %Import{
      files: [
        %{date: [2018, 1], path: first, fingerprint: "first-fingerprint"},
        %{date: [2018, 1], path: second, fingerprint: "second-fingerprint"}
      ],
      completed: MapSet.new([{"012018.csv", "first-fingerprint"}])
    }

    assert %Status{files: [%{complete: true}, %{complete: false}]} =
             Status.into(:running, data)
  end

  @tag :capture_log
  test "quarantines a conflicting VIN without rejecting fallback vehicle IDs" do
    {:ok, _pid} =
      start_supervised({Import, directory: "#{@dir}/09_identity_conflicts"})

    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run("Etc/UTC")

      TestHelper.eventually(
        fn ->
          assert %Status{
                   state: :complete,
                   rejected_rows: 1,
                   rejection_examples: [
                     %RejectedRow{row: 4, reason: :vehicle_conflict, fields: []}
                   ]
                 } = Import.get_status()
        end,
        delay: 50,
        attempts: 100
      )
    end

    position_dates = Position |> all() |> Enum.map(& &1.date)

    assert ~U[2018-01-01 10:01:00.000000Z] in position_dates
    assert ~U[2018-01-01 10:03:00.000000Z] in position_dates
    assert ~U[2018-01-01 10:04:00.000000Z] in position_dates
    refute ~U[2018-01-01 10:02:00.000000Z] in position_dates
  end

  test "filters rejection reports by exact file identities" do
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(tmp_import_dir!()), "Etc/UTC")

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new("first.csv", 2, :parse_error, [], "fingerprint-1")
             )

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new("second.csv", 3, :parse_error, [], "fingerprint-2")
             )

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new("first.csv", 4, :parse_error, [], "fingerprint-2")
             )

    assert %RejectionReport{count: 2, examples: examples} =
             Checkpoint.rejection_report(run.id, [
               {"first.csv", "fingerprint-1"},
               {"second.csv", "fingerprint-2"}
             ])

    assert Enum.map(examples, &{&1.file, &1.row}) == [{"first.csv", 2}, {"second.csv", 3}]
  end

  test "restores the row at which the import stopped apart from the rejected rows, beyond the example limit" do
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(tmp_import_dir!()), "Etc/UTC")
    limit = RejectionReport.max_examples()

    # Another file identity: not part of the report.
    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new("first.csv", 2, :date_limit_reached, [], "fingerprint-2")
             )

    for row <- 2..(limit + 2) do
      assert :inserted =
               Checkpoint.record_rejection(
                 run.id,
                 RejectedRow.new("first.csv", row, :parse_error, [], "fingerprint-1")
               )
    end

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new("first.csv", limit + 3, :date_limit_reached, [], "fingerprint-1")
             )

    assert %RejectionReport{count: count, examples: examples, date_limit_row: date_limit_row} =
             Checkpoint.rejection_report(run.id, [{"first.csv", "fingerprint-1"}])

    assert count == limit + 1
    assert length(examples) == limit
    refute Enum.any?(examples, &(&1.reason == :date_limit_reached))

    assert %RejectedRow{
             file: "first.csv",
             row: row,
             reason: :date_limit_reached,
             file_fingerprint: "fingerprint-1"
           } = date_limit_row

    assert row == limit + 3
  end

  test "keeps the row at which the import stopped out of the count and the example limit" do
    full =
      Enum.reduce(2..(RejectionReport.max_examples() + 1), %RejectionReport{}, fn row, report ->
        RejectionReport.record(report, RejectedRow.new("first.csv", row, :parse_error, [], "fp"))
      end)

    stop = RejectedRow.new("first.csv", 500, :date_limit_reached, [], "fp")

    assert %RejectionReport{count: count, examples: examples, date_limit_row: ^stop} =
             RejectionReport.put_date_limit_row(full, stop)

    assert count == RejectionReport.max_examples()
    assert examples == full.examples
  end

  @tag :capture_log
  test "reports a file error between car discovery and import startup" do
    directory = tmp_import_dir!()
    name = "TeslaFi12018.csv"
    path = Path.join(directory, name)
    File.cp!(Path.join([@dir, "08_resilient", name]), path)

    {:ok, import} = start_supervised({Import, directory: directory})

    with_mock Checkpoint, [:passthrough],
      set_car: fn run_id, car_id ->
        result = passthrough([run_id, car_id])
        File.write!(path, "unsupported delimiter\nsecond row\n")
        result
      end do
      assert :ok = Import.run("Etc/UTC")

      TestHelper.eventually(
        fn ->
          assert %Status{
                   state: :error,
                   message: %RuntimeError{message: "Unsupported delimiter"}
                 } = Import.get_status()

          assert Process.alive?(import)
        end,
        delay: 50,
        attempts: 100
      )
    end
  end

  @tag :capture_log
  test "finishes abort cleanup when the vehicle process already exited" do
    {:ok, import} = start_supervised({Import, directory: "#{@dir}/08_resilient"})

    with_mock Vehicle, [:passthrough],
      start_link: fn _opts ->
        Task.start_link(fn -> Process.sleep(:infinity) end)
      end do
      assert :ok = Import.run("Etc/UTC")

      TestHelper.eventually(
        fn ->
          assert {:running, %Import{pids: %{api: api, veh: veh}}} = :sys.get_state(import)
          assert Process.alive?(api)
          assert Process.alive?(veh)
        end,
        delay: 10,
        attempts: 100
      )

      {:running, %Import{pids: %{api: api, veh: veh}}} = :sys.get_state(import)
      vehicle_ref = Process.monitor(veh)
      api_ref = Process.monitor(api)

      Process.exit(veh, :kill)
      assert_receive {:DOWN, ^vehicle_ref, :process, ^veh, :killed}, 1000

      send(import, {:import_aborted, :vehicle_changed})

      assert_receive {:DOWN, ^api_ref, :process, ^api, :normal}, 1000
      assert %Status{state: :error, message: :vehicle_changed} = Import.get_status()
    end
  end

  test "restores an interrupted run with its saved timezone and imports the remaining file" do
    directory = tmp_import_dir!()
    first_name = "TeslaFi62016.csv"
    second_name = "TeslaFi72016.csv"

    File.cp!(Path.join([@dir, "01_complete", first_name]), Path.join(directory, first_name))
    File.cp!(Path.join([@dir, "01_complete", second_name]), Path.join(directory, second_name))

    first_path = Path.join(directory, first_name)
    {:ok, fingerprint} = Checkpoint.file_fingerprint(first_path)
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(directory), "America/Los_Angeles")
    :ok = Checkpoint.complete_file(run.id, {first_name, fingerprint})

    {:ok, _pid} = start_supervised({Import, directory: directory})

    assert %Status{
             state: :idle,
             resume_timezone: "America/Los_Angeles",
             files: [
               %{path: ^first_path, complete: true},
               %{path: second_path, complete: false}
             ]
           } = Import.get_status()

    assert second_path == Path.join(directory, second_name)

    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run("Europe/Berlin")

      TestHelper.eventually(
        fn ->
          assert %Status{state: :complete, files: [%{complete: true}, %{complete: true}]} =
                   Import.get_status()
        end,
        delay: 50,
        attempts: 100
      )
    end

    assert [%Run{status: :complete, timezone: "America/Los_Angeles"}] = Repo.all(Run)

    positions = all(Position)
    assert positions != []

    assert Enum.all?(positions, fn position ->
             DateTime.compare(position.date, ~U[2016-07-01 00:00:00Z]) != :lt
           end)
  end

  test "does not restore a completed checkpoint after the file changes" do
    directory = tmp_import_dir!()
    name = "TeslaFi12018.csv"
    path = Path.join(directory, name)
    File.cp!(Path.join([@dir, "08_resilient", name]), path)

    {:ok, old_fingerprint} = Checkpoint.file_fingerprint(path)
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(directory), "Etc/UTC")
    :ok = Checkpoint.complete_file(run.id, {name, old_fingerprint})

    File.write!(path, "\n", [:append])
    {:ok, new_fingerprint} = Checkpoint.file_fingerprint(path)
    refute new_fingerprint == old_fingerprint

    {:ok, _pid} = start_supervised({Import, directory: directory})

    assert %Status{state: :idle, files: [%{path: ^path, complete: false}]} =
             Import.get_status()
  end

  test "discards an interrupted run and permits a fresh run" do
    directory = tmp_import_dir!()
    name = "TeslaFi12018.csv"
    path = Path.join(directory, name)
    File.cp!(Path.join([@dir, "08_resilient", name]), path)

    source_key = Checkpoint.source_key(directory)
    {:ok, fingerprint} = Checkpoint.file_fingerprint(path)
    {:ok, run} = Checkpoint.start_run(source_key, "America/Los_Angeles")
    :ok = Checkpoint.complete_file(run.id, {name, fingerprint})

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new(path, 3, :parse_error, [], fingerprint)
             )

    {:ok, _pid} = start_supervised({Import, directory: directory})

    assert %Status{
             state: :idle,
             resume_timezone: "America/Los_Angeles",
             rejected_rows: 1,
             files: [%{complete: true}]
           } = Import.get_status()

    assert :ok = Import.discard_interrupted_run()

    assert %Status{
             state: :idle,
             resume_timezone: nil,
             rejected_rows: 0,
             files: [%{complete: false}]
           } = Import.get_status()

    assert %Run{status: :abandoned} = Repo.get!(Run, run.id)
    assert Checkpoint.get_active_run(source_key) == nil

    assert {:ok, %Run{timezone: "Etc/UTC"} = new_run} =
             Checkpoint.start_run(source_key, "Etc/UTC")

    assert Repo.get(Run, run.id) == nil
    assert Repo.get!(Run, new_run.id).status == :running
  end

  test "restores the last completed rejection report after restart" do
    directory = tmp_import_dir!()
    name = "TeslaFi12018.csv"
    path = Path.join(directory, name)
    File.cp!(Path.join([@dir, "08_resilient", name]), path)

    {:ok, fingerprint} = Checkpoint.file_fingerprint(path)
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(directory), "Etc/UTC")

    assert :inserted =
             Checkpoint.record_rejection(
               run.id,
               RejectedRow.new(path, 3, :parse_error, [], fingerprint)
             )

    :ok = Checkpoint.complete_run(run.id)
    {:ok, _pid} = start_supervised({Import, directory: directory})

    assert %Status{
             state: :idle,
             resume_timezone: nil,
             rejected_rows: 1,
             rejection_examples: [%RejectedRow{file: ^name, row: 3}]
           } = Import.get_status()
  end

  test "rejects an empty import without creating a run" do
    directory = tmp_import_dir!()
    {:ok, _pid} = start_supervised({Import, directory: directory})

    assert {:error, :no_files} = Import.run("Etc/UTC")
    assert Repo.aggregate(Run, :count) == 0
    assert %Status{state: :idle, files: []} = Import.get_status()
  end

  test "returns a safe error when a source already has an active run" do
    source_key = Checkpoint.source_key(tmp_import_dir!())

    assert {:ok, %Run{}} = Checkpoint.start_run(source_key, "Etc/UTC")
    assert {:error, %Ecto.Changeset{} = changeset} = Checkpoint.start_run(source_key, "Etc/UTC")
    assert {"has already been taken", _metadata} = changeset.errors[:source_key]
  end

  test "removes unreachable non-running runs and their dependent records on startup" do
    directory = tmp_import_dir!()
    current_source_key = Checkpoint.source_key(directory)

    assert {:ok, current_run} = Checkpoint.start_run(current_source_key, "Etc/UTC")
    assert :ok = Checkpoint.complete_run(current_run.id)

    assert {:ok, old_run} = Checkpoint.start_run("old-source-key", "Etc/UTC")
    assert :ok = Checkpoint.complete_file(old_run.id, {"old.csv", "old-fingerprint"})

    assert :inserted =
             Checkpoint.record_rejection(
               old_run.id,
               RejectedRow.new("old.csv", 2, :parse_error, [], "old-fingerprint")
             )

    old_checkpoint =
      Repo.one!(from f in FileCheckpoint, where: f.run_id == ^old_run.id)

    old_rejection =
      Repo.one!(from r in Rejection, where: r.run_id == ^old_run.id)

    assert :ok = Checkpoint.complete_run(old_run.id)
    assert {:ok, active_other_run} = Checkpoint.start_run("active-other-source-key", "Etc/UTC")

    assert {:ok, _pid} = start_supervised({Import, directory: directory})
    assert %Status{state: :idle} = Import.get_status()

    assert Repo.get(Run, old_run.id) == nil
    assert Repo.get(FileCheckpoint, old_checkpoint.id) == nil
    assert Repo.get(Rejection, old_rejection.id) == nil
    assert Repo.get!(Run, current_run.id).status == :complete
    assert Repo.get!(Run, active_other_run.id).status == :running
  end

  test "keeps prior runs when the configured source directory is unavailable" do
    missing_directory = Path.join(tmp_import_dir!(), "missing")

    assert {:ok, old_run} = Checkpoint.start_run("old-source-key", "Etc/UTC")
    assert :ok = Checkpoint.complete_run(old_run.id)

    assert {:ok, _pid} = start_supervised({Import, directory: missing_directory})
    assert %Status{state: :error, message: :enoent} = Import.get_status()

    assert Repo.get!(Run, old_run.id).status == :complete
  end

  @tag :capture_log
  test "captures a runtime failure inside the vehicle process" do
    {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/01_complete"})

    with_mock Repair, trigger_run: fn -> :ok end do
      with_mock Log, [:passthrough],
        insert_position: fn _car_or_drive, _attrs ->
          raise "injected position insert failure"
        end do
        assert :ok = Import.run("America/Los_Angeles")

        TestHelper.eventually(
          fn ->
            assert %Status{state: :error, message: message} = Import.get_status()
            assert inspect(message) =~ "injected position insert failure"
            assert Process.alive?(Process.whereis(Import))
            refute Process.whereis(:api_82420)
            refute Process.whereis(:import_82420)
          end,
          delay: 50,
          attempts: 100
        )
      end
    end
  end

  for {fixture, field} <- [
        {"11_out_of_range_integer", "drive_state.power"},
        {"12_out_of_range_numeric", "climate_state.outside_temp"}
      ] do
    @tag :capture_log
    test "rejects a row whose #{field} exceeds its column and keeps its drive" do
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/#{unquote(fixture)}"})

      with_mock Repair, trigger_run: fn -> :ok end do
        assert :ok = Import.run("Etc/UTC")

        TestHelper.eventually(
          fn ->
            assert %Status{
                     state: :complete,
                     rejected_rows: 1,
                     rejection_examples: [
                       %RejectedRow{
                         file: "012018.csv",
                         row: 5,
                         reason: :invalid_fields,
                         fields: [unquote(field)]
                       }
                     ]
                   } = Import.get_status()
          end,
          delay: 50,
          attempts: 100
        )
      end

      assert [
               %Drive{
                 id: drive_id,
                 duration_min: 3,
                 start_date: ~U[2018-01-01 10:00:00.000000Z],
                 end_date: ~U[2018-01-01 10:03:00.000000Z]
               }
             ] = all(Drive)

      drive_position_dates =
        Position
        |> where(drive_id: ^drive_id)
        |> order_by(:date)
        |> select([p], p.date)
        |> Repo.all()

      assert drive_position_dates == [
               ~U[2018-01-01 10:00:00.000000Z],
               ~U[2018-01-01 10:02:00.000000Z],
               ~U[2018-01-01 10:03:00.000000Z]
             ]
    end
  end

  # The car is created in the Import process itself from the first complete
  # row, not in the vehicle process: a vehicle_id beyond bigint crashed the
  # Import process with a DBConnection.EncodeError while it looked the car up.
  @tag :capture_log
  test "rejects a row whose vehicle_id exceeds bigint and creates the car from the next row" do
    directory = tmp_import_dir!()

    "#{@dir}/11_out_of_range_integer/012018.csv"
    |> File.read!()
    |> String.replace("09:58:00,1111111111,", "09:58:00,9223372036854775808,")
    |> then(&File.write!(Path.join(directory, "012018.csv"), &1))

    {:ok, _pid} = start_supervised({Import, directory: directory})

    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run("Etc/UTC")

      TestHelper.eventually(
        fn ->
          assert %Status{
                   state: :complete,
                   rejected_rows: 2,
                   rejection_examples: [
                     %RejectedRow{row: 2, reason: :invalid_fields, fields: ["vehicle_id"]},
                     %RejectedRow{row: 5, reason: :invalid_fields, fields: ["drive_state.power"]}
                   ]
                 } = Import.get_status()
        end,
        delay: 50,
        attempts: 100
      )
    end

    assert [%Car{vid: 1_111_111_111}] = all(Car)
  end

  describe "a session whose values cannot be stored" do
    @describetag :capture_log

    test "is removed and reported, and the import continues" do
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/10_unstorable_session"})

      with_mock Repair, trigger_run: fn -> :ok end do
        assert :ok = Import.run("Etc/UTC")

        TestHelper.eventually(
          fn ->
            assert %Status{
                     state: :complete,
                     rejected_rows: 1,
                     rejection_examples: [
                       %RejectedRow{
                         file: "012018.csv",
                         row: 7,
                         reason: :unstorable_session,
                         fields: []
                       }
                     ]
                   } = Import.get_status()
          end,
          delay: 50,
          attempts: 100
        )
      end

      assert %Rejection{
               file_name: "012018.csv",
               row: 7,
               reason: :unstorable_session,
               fields: []
             } = Repo.one!(Rejection)

      # The drive that spanned 30 days is gone with all its positions; the
      # later drive is imported.
      assert [
               %Drive{
                 id: drive_id,
                 duration_min: 2,
                 start_date: ~U[2018-01-31 10:06:00.000000Z],
                 end_date: ~U[2018-01-31 10:08:00.000000Z]
               }
             ] = all(Drive)

      positions = all(Position)
      position_dates = Enum.map(positions, & &1.date)

      for date <- [
            ~U[2018-01-01 10:00:00.000000Z],
            ~U[2018-01-01 10:01:00.000000Z],
            ~U[2018-01-31 10:02:00.000000Z],
            ~U[2018-01-31 10:03:00.000000Z]
          ] do
        refute date in position_dates
      end

      assert Enum.all?(positions, &(&1.drive_id in [nil, drive_id]))
      assert Enum.count(positions, &(&1.drive_id == drive_id)) == 3
    end

    test "does not remove an open drive TeslaMate logged before the import" do
      {:ok, car} =
        Log.create_car(%{
          name: "Unstorable",
          eid: 42,
          vid: 1_111_111_111,
          vin: "1YYSA1YYYFF08YYYY"
        })

      {:ok, _} = Log.start_state(car, :online, date: ~U[2018-03-01 09:00:00.000000Z])
      {:ok, native_drive} = Log.start_drive(car, ~U[2018-03-01 09:10:00.000000Z])

      {:ok, native_position} =
        Log.insert_position(native_drive, %{
          date: ~U[2018-03-01 09:10:00.000000Z],
          latitude: 52.0,
          longitude: 13.0
        })

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/10_unstorable_session"})

      with_mock Repair, trigger_run: fn -> :ok end do
        assert :ok = Import.run("Etc/UTC")

        TestHelper.eventually(
          fn ->
            assert %Status{
                     state: :complete,
                     rejected_rows: 1,
                     rejection_examples: [%RejectedRow{row: 7, reason: :unstorable_session}]
                   } = Import.get_status()
          end,
          delay: 50,
          attempts: 100
        )
      end

      assert [%Drive{id: native_drive_id, end_date: nil}, %Drive{duration_min: 2}] = all(Drive)
      assert native_drive_id == native_drive.id
      assert %Position{drive_id: ^native_drive_id} = Repo.get!(Position, native_position.id)
    end

    test "aborts when no open session of the import can be removed" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/10_unstorable_session"})
      test = self()

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, test) end do
        with_mock Log, [:passthrough],
          insert_position: fn
            %Car{}, _attrs ->
              raise DBConnection.EncodeError, "injected encode error"

            drive, attrs ->
              passthrough([drive, attrs])
          end do
          assert :ok = Import.run("Etc/UTC")

          TestHelper.eventually(
            fn ->
              assert %Status{
                       state: :error,
                       message:
                         {%DBConnection.EncodeError{message: "injected encode error"}, _stack},
                       rejected_rows: 0
                     } = Import.get_status()

              assert Process.alive?(import)
              refute Process.whereis(:api_Unstorable)
              refute Process.whereis(:import_Unstorable)
            end,
            delay: 50,
            attempts: 100
          )
        end
      end

      assert Repo.all(Rejection) == []
      refute_received :trigger_run
    end

    test "aborts when the same row fails to be stored a second time" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/10_unstorable_session"})
      starts = :counters.new(1, [])

      with_mock Repair, trigger_run: fn -> :ok end do
        with_mock Vehicle, [:passthrough],
          start_link: fn opts ->
            :counters.add(starts, 1, 1)

            case :counters.get(starts, 1) do
              1 ->
                passthrough([opts])

              _restart ->
                # Fails to store before it is served another row.
                error = %DBConnection.EncodeError{message: "injected encode error"}
                {:ok, spawn_link(fn -> exit({error, []}) end)}
            end
          end do
          assert :ok = Import.run("Etc/UTC")

          TestHelper.eventually(
            fn ->
              assert %Status{
                       state: :error,
                       message: {%DBConnection.EncodeError{message: "injected encode error"}, []},
                       rejected_rows: 1,
                       rejection_examples: [%RejectedRow{row: 7, reason: :unstorable_session}]
                     } = Import.get_status()

              assert Process.alive?(import)
              refute Process.whereis(:api_Unstorable)
            end,
            delay: 50,
            attempts: 100
          )

          assert :counters.get(starts, 1) == 2
        end
      end
    end
  end

  describe "rows at or after the data TeslaMate already has" do
    # The car of 21_state_change_row is parked online at 10:00 and 10:01 and
    # asleep at 10:30 (row 4) and 11:00 on 1 January 2018.
    @describetag :capture_log

    test "are reported under the first of them, after the rows before it are imported" do
      {:ok, car} = create_car("StateChange")
      {:ok, _} = Log.start_state(car, :online, date: ~U[2018-01-01 10:30:00Z])

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/21_state_change_row"})
      import!("Etc/UTC", :complete)

      assert %Status{
               rejected_rows: 0,
               rejection_examples: [],
               date_limit_row: %RejectedRow{
                 file: "012018.csv",
                 row: 4,
                 reason: :date_limit_reached,
                 fields: []
               }
             } = Import.get_status()

      assert %Rejection{file_name: "012018.csv", row: 4, reason: :date_limit_reached} =
               Repo.one!(Rejection)

      assert [_ | _] = positions = all(Position)

      for %Position{date: date} <- positions do
        assert DateTime.compare(date, ~U[2018-01-01 10:30:00Z]) == :lt
      end

      assert [
               %State{start_date: ~U[2018-01-01 10:30:00.000000Z], end_date: nil, state: :online},
               %State{
                 start_date: ~U[2018-01-01 10:00:00.000000Z],
                 end_date: ~U[2018-01-01 10:30:00.000000Z],
                 state: :online
               }
             ] = all(State)
    end

    test "are reported under the first row when that is one of them, and nothing is imported" do
      {:ok, car} = create_car("StateChange")
      {:ok, _} = Log.start_state(car, :online, date: ~U[2018-01-01 10:00:00Z])

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/21_state_change_row"})
      import!("Etc/UTC", :complete)

      assert %Status{
               rejected_rows: 0,
               rejection_examples: [],
               date_limit_row: %RejectedRow{
                 file: "012018.csv",
                 row: 2,
                 reason: :date_limit_reached,
                 fields: []
               }
             } = Import.get_status()

      assert %Rejection{file_name: "012018.csv", row: 2, reason: :date_limit_reached} =
               Repo.one!(Rejection)

      assert all(Position) == []
      assert all(Drive) == []

      assert [%State{start_date: ~U[2018-01-01 10:00:00.000000Z], end_date: nil, state: :online}] =
               all(State)
    end

    test "stay reported after a restart" do
      {:ok, car} = create_car("StateChange")
      {:ok, _} = Log.start_state(car, :online, date: ~U[2018-01-01 10:00:00Z])

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/21_state_change_row"})
      import!("Etc/UTC", :complete)

      :ok = stop_supervised(Import)
      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/21_state_change_row"})

      assert %Status{
               state: :idle,
               resume_timezone: nil,
               rejected_rows: 0,
               rejection_examples: [],
               date_limit_row: %RejectedRow{
                 file: "012018.csv",
                 row: 2,
                 reason: :date_limit_reached
               }
             } = Import.get_status()
    end
  end

  describe "a session still open when the import ends" do
    @describetag :capture_log

    test "is closed with the dates of its first and last position when the import completes" do
      {:ok, car} = create_car("OpenDrive")
      native = native_sessions(car)

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/22_open_drive_at_end"})
      import!("Etc/UTC", :complete)

      assert [
               %Drive{id: native_drive_id, end_date: nil},
               %Drive{
                 car_id: car_id,
                 start_date: ~U[2018-01-01 10:02:00.000000Z],
                 end_date: ~U[2018-01-01 10:03:00.000000Z],
                 duration_min: 1,
                 start_km: 1609.504934,
                 end_km: 1609.826803
               }
             ] = all(Drive)

      assert car_id == car.id
      assert native_drive_id == native.drive.id
      assert_untouched(native)
    end

    test "is completed with the dates of its first and last charge when the import completes" do
      {:ok, car} = create_car("OpenCharge")
      native = native_sessions(car)

      {:ok, _pid} = start_supervised({Import, directory: "#{@dir}/25_open_charge_at_end"})
      import!("Etc/UTC", :complete)

      assert [
               %ChargingProcess{id: native_cproc_id, end_date: nil},
               %ChargingProcess{
                 car_id: car_id,
                 start_date: ~U[2018-01-01 10:02:00.000000Z],
                 end_date: ~U[2018-01-01 10:04:00.000000Z],
                 duration_min: 2,
                 charge_energy_added: charge_energy_added,
                 start_battery_level: 60,
                 end_battery_level: 61
               }
             ] = all(ChargingProcess)

      assert car_id == car.id
      assert native_cproc_id == native.charging_process.id
      assert Decimal.equal?(charge_energy_added, decimal(0.4))
      assert_untouched(native)
    end

    test "is closed when the vehicle process fails" do
      {:ok, car} = create_car("OpenDrive")
      native = native_sessions(car)

      {:ok, import} = start_supervised({Import, directory: driving_import_dir!()})
      test = self()

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, test) end do
        with_mock Log, [:passthrough],
          insert_position: fn drive_or_car, attrs ->
            if drive_position_at?(drive_or_car, attrs, ~U[2018-01-01 10:05:00Z]) do
              raise "injected position insert failure"
            else
              passthrough([drive_or_car, attrs])
            end
          end do
          assert :ok = Import.run("Etc/UTC")

          TestHelper.eventually(
            fn ->
              assert %Status{state: :error, message: message} = Import.get_status()
              assert inspect(message) =~ "injected position insert failure"
              assert Process.alive?(import)
            end,
            delay: 50,
            attempts: 100
          )
        end
      end

      assert_driving_import_closed()
      assert_untouched(native)
      assert_received :trigger_run
    end

    for {trigger, abort, reason} <- [
          {"the import aborts", &__MODULE__.abort_import/1, :vehicle_changed},
          {"the FakeApi fails", &__MODULE__.fail_api/1, :injected_failure}
        ] do
      test "is closed once the vehicle process is down when #{trigger}" do
        {:ok, car} = create_car("OpenDrive")
        native = native_sessions(car)

        {:ok, import} = start_supervised({Import, directory: driving_import_dir!()})
        test = self()

        with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, test) end do
          with_blocked_drive_position_at(~U[2018-01-01 10:05:00Z], fn veh, vehicle_ref ->
            unquote(abort).(import)

            assert_receive {:DOWN, ^vehicle_ref, :process, ^veh, :killed}, 1000
            assert_receive :trigger_run, 1000
          end)
        end

        # The abort reason stays the one of the abort.
        assert %Status{state: :error, message: unquote(reason)} = Import.get_status()
        assert Process.alive?(import)
        assert_driving_import_closed()
        assert_untouched(native)
      end
    end

    test "is closed when the import restarts after it went down" do
      {:ok, import} = start_supervised({Import, directory: driving_import_dir!()})
      test = self()

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, test) end do
        with_blocked_drive_position_at(~U[2018-01-01 10:05:00Z], fn veh, vehicle_ref ->
          Process.exit(import, :kill)
          assert_receive {:DOWN, ^vehicle_ref, :process, ^veh, :killed}, 1000

          TestHelper.eventually(
            fn ->
              restarted = Process.whereis(Import)
              assert is_pid(restarted) and restarted != import
              assert %Status{state: :idle, resume_timezone: "Etc/UTC"} = Import.get_status()
            end,
            delay: 50,
            attempts: 100
          )
        end)
      end

      assert_driving_import_closed()
      assert_received :trigger_run
    end

    test "is closed when an interrupted run is restored, once its vehicle process is down" do
      directory = tmp_import_dir!()
      File.cp!("#{@dir}/22_open_drive_at_end/012018.csv", Path.join(directory, "012018.csv"))

      {:ok, car} = create_car("OpenDrive")
      native = native_sessions(car)
      date_limit = native.date_limit

      {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(directory), "Etc/UTC")
      :ok = Checkpoint.set_car(run.id, car.id)
      :ok = Checkpoint.capture_date_limit(run.id, date_limit)

      drive =
        open_drive(car, [
          ~U[2018-01-01 10:02:00Z],
          {~U[2018-01-01 10:03:00Z], 1.5},
          {~U[2018-01-01 10:04:00Z], 3.0}
        ])

      cproc = open_charging_process(car, [~U[2018-01-02 10:00:00Z], ~U[2018-01-02 10:30:00Z]])

      orphan = spawn(fn -> Process.sleep(:infinity) end)
      true = Process.register(orphan, :import_OpenDrive)
      orphan_ref = Process.monitor(orphan)

      test = self()

      with_mock Repair, trigger_run: fn -> ok_fn(:trigger_run, test) end do
        {:ok, _pid} = start_supervised({Import, directory: directory})
        assert %Status{state: :idle, resume_timezone: "Etc/UTC"} = Import.get_status()
      end

      assert_receive {:DOWN, ^orphan_ref, :process, ^orphan, :killed}, 1000
      assert_received :trigger_run

      assert %Drive{
               start_date: ~U[2018-01-01 10:02:00.000000Z],
               end_date: ~U[2018-01-01 10:04:00.000000Z],
               duration_min: 2,
               distance: 3.0
             } = Repo.get!(Drive, drive.id)

      assert %ChargingProcess{
               start_date: ~U[2018-01-02 10:00:00.000000Z],
               end_date: ~U[2018-01-02 10:30:00.000000Z],
               duration_min: 30
             } = Repo.get!(ChargingProcess, cproc.id)

      assert_untouched(native)
    end

    test "is removed when the database cannot store it closed, and the import completes" do
      directory = tmp_import_dir!()

      File.write!(Path.join(directory, "012018.csv"), unstorable_drive_rows())

      {:ok, import} = start_supervised({Import, directory: directory})
      import!("Etc/UTC", :complete)

      # Reported under the row the FakeApi served last: the last one.
      assert %Status{
               rejected_rows: 1,
               rejection_examples: [
                 %RejectedRow{file: "012018.csv", row: 6, reason: :unstorable_session}
               ]
             } = Import.get_status()

      assert %Rejection{file_name: "012018.csv", row: 6, reason: :unstorable_session} =
               Repo.one!(Rejection)

      assert Process.alive?(import)
      assert all(Drive) == []

      position_dates = Enum.map(all(Position), & &1.date)

      for date <- [
            ~U[2018-01-01 10:00:00.000000Z],
            ~U[2018-01-01 10:01:00.000000Z],
            ~U[2018-01-31 10:02:00.000000Z]
          ] do
        refute date in position_dates
      end
    end

    test "stays open and keeps the run active when the database rejects closing it otherwise" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/22_open_drive_at_end"})

      with_mock Log, [:passthrough],
        close_drive: fn _drive -> raise Postgrex.Error, message: "injected close failure" end do
        import!("Etc/UTC", {:error, :sessions_left_open})
      end

      assert Process.alive?(import)
      assert [%Drive{end_date: nil, duration_min: nil}] = all(Drive)
      assert [%Run{status: :running}] = Repo.all(Run)
    end

    test "stays open, and the import leaves no process behind, so a new run starts and reports where it stops" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/22_open_drive_at_end"})

      with_mock Log, [:passthrough],
        close_drive: fn _drive -> raise Postgrex.Error, message: "injected close failure" end do
        import!("Etc/UTC", {:error, :sessions_left_open})
      end

      refute Process.whereis(:api_OpenDrive)
      refute Process.whereis(:import_OpenDrive)

      assert :ok = Import.discard_interrupted_run()
      import!("Etc/UTC", :complete)

      assert Process.whereis(Import) == import

      # The discarded run stored data from the first row on, so the new run
      # captures its start as date_limit and stops at the first row.
      assert %Status{
               rejected_rows: 0,
               rejection_examples: [],
               date_limit_row: %RejectedRow{
                 file: "012018.csv",
                 row: 2,
                 reason: :date_limit_reached
               }
             } = Import.get_status()
    end

    test "stays open and keeps the run active when removing it fails" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/22_open_drive_at_end"})

      with_mock Log, [:passthrough],
        close_drive: fn _drive -> raise DBConnection.EncodeError, "injected encode error" end,
        delete_open_session: fn _drive -> {:error, :injected_failure} end do
        import!("Etc/UTC", {:error, :sessions_left_open})
      end

      assert Process.alive?(import)
      assert [%Drive{end_date: nil, duration_min: nil}] = all(Drive)
      assert [%Run{status: :running}] = Repo.all(Run)
      assert Repo.all(Rejection) == []
    end

    # Abort reads the row the FakeApi served last while it runs; without the
    # FakeApi there is no row to report a removal under.
    for {trigger, abort, reason, removed?} <- [
          {"the import aborts", &__MODULE__.abort_import/1, :vehicle_changed, true},
          {"the FakeApi fails", &__MODULE__.fail_unstorable_api/1, :injected_failure, false}
        ] do
      test "#{if removed?, do: "is removed and reported", else: "stays open"} when the database cannot store it closed, and #{trigger}" do
        directory = tmp_import_dir!()

        File.write!(
          Path.join(directory, "012018.csv"),
          unstorable_drive_rows() <>
            "2018-01-31 10:03:00,1111111111,Unstorable,1YYSA1YYYFF08YYYY,42,online," <>
            "51.5040,-0.1240,D,20,8,1000.6,59,59,199.4,194.4,197.4,8.0,20.0,1,21.0,21.0," <>
            "model3,74D,AeroTurbine19\n"
        )

        {:ok, import} = start_supervised({Import, directory: directory})

        with_mock Repair, trigger_run: fn -> :ok end do
          with_blocked_drive_position_at(~U[2018-01-31 10:03:00Z], fn veh, vehicle_ref ->
            unquote(abort).(import)
            assert_receive {:DOWN, ^vehicle_ref, :process, ^veh, :killed}, 1000

            TestHelper.eventually(
              fn -> assert %Status{state: :error} = Import.get_status() end,
              delay: 50,
              attempts: 100
            )
          end)
        end

        assert %Status{state: :error, message: unquote(reason)} = status = Import.get_status()
        assert Process.alive?(import)
        assert [%Run{status: :running}] = Repo.all(Run)

        if unquote(removed?) do
          # Row 7, 10:03 on 31 January, is the row the FakeApi served last.
          assert %Status{
                   rejected_rows: 1,
                   rejection_examples: [%RejectedRow{row: 7, reason: :unstorable_session}]
                 } = status

          assert all(Drive) == []
        else
          assert %Status{rejected_rows: 0} = status
          assert [%Drive{end_date: nil}] = all(Drive)
        end
      end
    end

    test "stays open when the database cannot store it closed, and an interrupted run is restored" do
      %{directory: directory, run: run, drive: drive} = interrupted_unstorable_run!()

      with_mock Repair, trigger_run: fn -> :ok end do
        {:ok, import} = start_supervised({Import, directory: directory})
        assert %Status{state: :idle, rejected_rows: 0} = Import.get_status()
        assert Process.alive?(import)
      end

      assert %Drive{end_date: nil} = Repo.get!(Drive, drive.id)
      assert Repo.aggregate(from(p in Position, where: p.drive_id == ^drive.id), :count) == 2
      assert %Run{status: :running} = Repo.get!(Run, run.id)
      assert Repo.all(Rejection) == []
    end

    test "keeps a run active whose files are all imported" do
      %{directory: directory, run: run, drive: drive} = interrupted_unstorable_run!()

      {:ok, import} = start_supervised({Import, directory: directory})
      import!("Etc/UTC", {:error, :sessions_left_open})

      assert Process.alive?(import)
      assert %Drive{end_date: nil} = Repo.get!(Drive, drive.id)
      assert %Run{status: :running} = Repo.get!(Run, run.id)
      assert Repo.all(Rejection) == []
    end

    test "stays completed when the database fails after storing it" do
      {:ok, import} = start_supervised({Import, directory: "#{@dir}/25_open_charge_at_end"})

      with_mock Log, [:passthrough],
        complete_charging_process: fn cproc ->
          {:ok, _cproc} = passthrough([cproc])
          raise DBConnection.EncodeError, "injected encode error"
        end do
        import!("Etc/UTC", :complete)
      end

      assert Process.alive?(import)

      assert [
               %ChargingProcess{
                 start_date: ~U[2018-01-01 10:02:00.000000Z],
                 end_date: ~U[2018-01-01 10:04:00.000000Z]
               }
             ] = all(ChargingProcess)
    end
  end

  def abort_import(import), do: send(import, {:import_aborted, :vehicle_changed})

  def fail_api(_import) do
    true = :api_OpenDrive |> Process.whereis() |> Process.exit(:injected_failure)
  end

  def fail_unstorable_api(_import) do
    true = :api_Unstorable |> Process.whereis() |> Process.exit(:injected_failure)
  end

  # The car parks and drives from 10:00 on 1 January; the file ends while it
  # drives on 31 January, at row 6. Closed, the drive would last longer than
  # its duration_min column holds.
  defp unstorable_drive_rows do
    "#{@dir}/10_unstorable_session/012018.csv"
    |> File.stream!()
    |> Enum.take(6)
    |> Enum.join()
  end

  # A run whose only file is imported, interrupted before it completed, that
  # left a drive open that the database cannot store closed.
  defp interrupted_unstorable_run! do
    directory = tmp_import_dir!()
    path = Path.join(directory, "012018.csv")
    File.write!(path, unstorable_drive_rows())

    {:ok, car} = create_car("Unstorable")
    {:ok, fingerprint} = Checkpoint.file_fingerprint(path)
    {:ok, run} = Checkpoint.start_run(Checkpoint.source_key(directory), "Etc/UTC")
    :ok = Checkpoint.set_car(run.id, car.id)
    :ok = Checkpoint.capture_date_limit(run.id, nil)
    :ok = Checkpoint.complete_file(run.id, {"012018.csv", fingerprint})

    drive = open_drive(car, [~U[2018-01-01 10:00:00Z], {~U[2018-01-31 10:02:00Z], 0.5}])

    %{directory: directory, run: run, drive: drive}
  end

  defp import!(timezone, final_state) do
    with_mock Repair, trigger_run: fn -> :ok end do
      assert :ok = Import.run(timezone)

      TestHelper.eventually(
        fn -> assert final_state == status_state(Import.get_status()) end,
        delay: 50,
        attempts: 100
      )
    end
  end

  defp status_state(%Status{state: :error, message: message}), do: {:error, message}
  defp status_state(%Status{state: state}), do: state

  defp create_car(name) do
    Log.create_car(%{name: name, eid: 42, vid: 1_111_111_111, vin: "1YYSA1YYYFF08YYYY"})
  end

  # Sessions TeslaMate logged itself, open since it went down while the car
  # drove and charged, after the earliest state it logged: the date_limit of
  # an import.
  defp native_sessions(car) do
    date_limit = ~U[2018-03-01 09:00:00.000000Z]
    {:ok, _} = Log.start_state(car, :online, date: date_limit)

    drive = open_drive(car, [~U[2018-03-01 09:10:00Z], {~U[2018-03-01 09:20:00Z], 5.0}])
    cproc = open_charging_process(car, [~U[2018-03-01 10:00:00Z], ~U[2018-03-01 10:30:00Z]])

    %{date_limit: date_limit, drive: drive, charging_process: cproc}
  end

  defp assert_untouched(%{drive: drive, charging_process: cproc}) do
    assert Repo.get!(Drive, drive.id) == drive
    assert Repo.get!(ChargingProcess, cproc.id) == cproc
    assert Repo.aggregate(from(p in Position, where: p.drive_id == ^drive.id), :count) == 2
  end

  # A position is a date or a {date, odometer} pair.
  defp open_drive(car, positions) do
    positions =
      Enum.map(positions, fn
        {%DateTime{} = date, odometer} -> {date, odometer}
        %DateTime{} = date -> {date, 0.0}
      end)

    [{start_date, _odometer} | _] = positions
    {:ok, drive} = Log.start_drive(car, start_date)

    for {date, odometer} <- positions do
      {:ok, _} =
        Log.insert_position(drive, %{
          date: date,
          latitude: 52.0,
          longitude: 13.0,
          odometer: odometer,
          ideal_battery_range_km: 250,
          rated_battery_range_km: 240
        })
    end

    Repo.get!(Drive, drive.id)
  end

  defp open_charging_process(car, [first | _] = dates) do
    {:ok, cproc} =
      Log.start_charging_process(car, %{date: first, latitude: 52.0, longitude: 13.0}, first)

    for {date, i} <- Enum.with_index(dates) do
      {:ok, _} =
        Log.insert_charge(cproc, %{
          date: date,
          battery_level: 50 + i,
          charge_energy_added: 0.5 * i,
          charger_power: 11,
          ideal_battery_range_km: 250 + i
        })
    end

    Repo.get!(ChargingProcess, cproc.id)
  end

  # The car of 22_open_drive_at_end parks and then drives from 10:02 until
  # the file ends at 10:05.
  defp driving_import_dir! do
    directory = tmp_import_dir!()
    fixture = File.read!("#{@dir}/22_open_drive_at_end/012018.csv")

    rows = """
    2018-01-01 10:04:00,1111111111,OpenDrive,1YYSA1YYYFF08YYYY,42,online,51.5030,-0.1230,D,20,8,1000.5,59,59,199.5,194.5,197.5,8.0,20.0,1,21.0,21.0,model3,74D,AeroTurbine19
    2018-01-01 10:05:00,1111111111,OpenDrive,1YYSA1YYYFF08YYYY,42,online,51.5040,-0.1240,D,20,8,1000.7,59,59,199.3,194.3,197.3,8.0,20.0,1,21.0,21.0,model3,74D,AeroTurbine19
    """

    File.write!(Path.join(directory, "012018.csv"), fixture <> rows)
    directory
  end

  # The drive of driving_import_dir!/0 as the vehicle process left it when
  # it stopped before storing the position at 10:05.
  defp assert_driving_import_closed do
    drive_id =
      Repo.one!(
        from p in Position,
          where: p.date == ^~U[2018-01-01 10:02:00.000000Z],
          select: p.drive_id
      )

    assert %Drive{
             start_date: ~U[2018-01-01 10:02:00.000000Z],
             end_date: ~U[2018-01-01 10:04:00.000000Z],
             duration_min: 2,
             start_km: 1609.504934,
             end_km: 1610.148672
           } = Repo.get!(Drive, drive_id)
  end

  # Runs the import until its vehicle process blocks storing the drive
  # position at date and hands that process and its monitor to fun.
  #
  # The vehicle process first confirms a message that followed the monitor.
  # Signals only keep their order between the same two processes: without the
  # confirmation, the import can kill the vehicle process before the monitor
  # reaches it, and the monitor reports :noproc instead of the reason.
  defp with_blocked_drive_position_at(date, fun) do
    test = self()

    with_mock Log, [:passthrough],
      insert_position: fn drive_or_car, attrs ->
        if drive_position_at?(drive_or_car, attrs, date) do
          send(test, {:blocked, self()})

          receive do
            {:monitored, ref} -> send(test, {:monitored, ref})
          end

          Process.sleep(:infinity)
        else
          passthrough([drive_or_car, attrs])
        end
      end do
      assert :ok = Import.run("Etc/UTC")
      assert_receive {:blocked, veh}, 5000
      vehicle_ref = Process.monitor(veh)
      send(veh, {:monitored, vehicle_ref})
      assert_receive {:monitored, ^vehicle_ref}, 1000
      fun.(veh, vehicle_ref)
    end
  end

  defp drive_position_at?(%Drive{}, %{date: date}, at), do: DateTime.compare(date, at) == :eq
  defp drive_position_at?(_car, _attrs, _at), do: false

  defp ok_fn(name, pid) do
    send(pid, name)
    :ok
  end

  defp all(struct) do
    struct
    |> order_by(:id)
    |> Repo.all()
  end

  defp tmp_import_dir! do
    directory =
      Path.join(
        System.tmp_dir!(),
        "teslamate-import-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    directory
  end
end
