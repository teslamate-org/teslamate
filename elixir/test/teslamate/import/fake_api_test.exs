defmodule TeslaMate.Import.FakeApiTest do
  use ExUnit.Case, async: true

  alias TeslaApi.Vehicle
  alias TeslaApi.Vehicle.State.Drive
  alias TeslaMate.Import.{FakeApi, RejectedRow}

  test "continues across reject-only chunks and reports every rejection once" do
    name = :"fake_api_#{System.unique_integer([:positive])}"

    rejections =
      Enum.map(1..1000, fn row ->
        {:reject, RejectedRow.new("TeslaFi12018.csv", row, :parse_error)}
      end)

    vehicle = %Vehicle{drive_state: %Drive{timestamp: 1}}
    stream = Stream.map(rejections ++ [{:vehicle, vehicle, :row_1001}], & &1)

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{[2018, 1], stream}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    caller = Task.async(fn -> FakeApi.get_vehicle(name, 1) end)

    Enum.each(1..1000, fn row ->
      assert_receive {:rejected_row, %RejectedRow{row: ^row}}, 1000
    end)

    assert {:ok, ^vehicle} = Task.await(caller, 1000)
    refute_receive {:rejected_row, _rejected_row}
  end

  test "serves callers in FIFO order while the next chunk is pending" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    parent = self()

    rejections =
      Enum.map(1..500, fn row ->
        {:reject, RejectedRow.new("TeslaFi12018.csv", row, :parse_error)}
      end)

    first_vehicle = %Vehicle{drive_state: %Drive{timestamp: 1}}
    second_vehicle = %Vehicle{drive_state: %Drive{timestamp: 2}}

    delayed_vehicles =
      Stream.resource(
        fn ->
          send(parent, {:tail_waiting, self()})

          receive do
            :release_tail ->
              [{:vehicle, first_vehicle, :row_501}, {:vehicle, second_vehicle, :row_502}]
          end
        end,
        fn
          [] -> {:halt, []}
          vehicles -> {vehicles, []}
        end,
        fn _ -> :ok end
      )

    stream = Stream.concat(rejections, delayed_vehicles)

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"TeslaFi12018.csv", stream}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    first_caller = Task.async(fn -> FakeApi.get_vehicle(name, 1) end)

    Enum.each(1..500, fn row ->
      assert_receive {:rejected_row, %RejectedRow{row: ^row}}, 1000
    end)

    assert_receive {:tail_waiting, producer}, 1000

    second_caller = Task.async(fn -> FakeApi.get_vehicle_with_state(name, 1) end)

    TestHelper.eventually(
      fn -> assert :queue.len(:sys.get_state(name).waiters) == 2 end,
      delay: 10,
      attempts: 100
    )

    send(producer, :release_tail)

    assert {:ok, ^first_vehicle} = Task.await(first_caller, 1000)
    assert {:ok, ^second_vehicle} = Task.await(second_caller, 1000)
  end

  test "reports the source row of the vehicle event it served last" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    first_vehicle = %Vehicle{drive_state: %Drive{timestamp: 1}}
    second_vehicle = %Vehicle{drive_state: %Drive{timestamp: 2}}

    stream =
      Stream.map(
        [
          {:vehicle, first_vehicle, :row_2},
          {:reject, RejectedRow.new("012018.csv", 3, :parse_error)},
          {:vehicle, second_vehicle, :row_4}
        ],
        & &1
      )

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"012018.csv", stream}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert FakeApi.last_served_row(name) == nil
    assert {:ok, ^first_vehicle} = FakeApi.get_vehicle(name, 1)
    assert FakeApi.last_served_row(name) == :row_2
    assert {:ok, ^second_vehicle} = FakeApi.get_vehicle_with_state(name, 1)
    assert_receive {:rejected_row, %RejectedRow{row: 3}}
    assert FakeApi.last_served_row(name) == :row_4

    assert {:error, :import_complete} = FakeApi.get_vehicle(name, 1)
    assert FakeApi.last_served_row(name) == :row_4
  end

  test "the data fetch that reads the checked row again reports that row as served last" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    checked = %Vehicle{state: "online", drive_state: %Drive{timestamp: 1}}
    next = %Vehicle{state: "online", drive_state: %Drive{timestamp: 2}}
    rows = [{:vehicle, checked, :row_2}, {:vehicle, next, :row_3}]

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"012018.csv", Stream.map(rows, & &1)}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert {:ok, ^checked} = FakeApi.get_vehicle(name, 1)
    assert FakeApi.last_served_row(name) == :row_2
    assert {:ok, ^checked} = FakeApi.get_vehicle_with_state(name, 1)
    assert FakeApi.last_served_row(name) == :row_2
    assert {:ok, ^next} = FakeApi.get_vehicle_with_state(name, 1)
    assert FakeApi.last_served_row(name) == :row_3
  end

  test "marks the final file complete only after the next fetch boundary" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    file_id = {"TeslaFi12018.csv", "fingerprint"}
    vehicle = %Vehicle{drive_state: %Drive{timestamp: 1}}

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{file_id, Stream.map([{:vehicle, vehicle, :row_2}], & &1)}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert {:ok, ^vehicle} = FakeApi.get_vehicle(name, 1)
    refute_receive {:done, _file_id}
    refute_receive :done

    next_fetch = Task.async(fn -> FakeApi.get_vehicle(name, 1) end)

    assert_receive {:done, ^file_id}, 1000
    assert_receive :done, 1000
    assert {:error, :import_complete} = Task.await(next_fetch, 1000)
  end

  test "stops at the first row at or after date_limit and reports it before the import completes, unserved" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    file_id = {"012018.csv", "fingerprint"}
    before = %Vehicle{drive_state: %Drive{timestamp: 1_514_802_540_000}}
    at = %Vehicle{drive_state: %Drive{timestamp: 1_514_802_600_000}}
    later = %Vehicle{drive_state: %Drive{timestamp: 1_514_802_660_000}}
    rows = [{:vehicle, before, :row_2}, {:vehicle, at, :row_3}, {:vehicle, later, :row_4}]

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{file_id, Stream.map(rows, & &1)}],
       date_limit: ~U[2018-01-01 10:30:00Z],
       pid: self()}
    )

    assert {:ok, ^before} = FakeApi.get_vehicle(name, 1)
    assert {:error, :import_complete} = FakeApi.get_vehicle(name, 1)

    # The reply follows the messages to the import, so they are all here.
    assert [{:date_limit_reached, :row_3}, {:done, ^file_id}, :done] = mailbox()
    assert FakeApi.last_served_row(name) == :row_2
    assert {:error, :import_complete} = FakeApi.get_vehicle(name, 1)
    assert mailbox() == []
  end

  test "reports no row when the files end before date_limit" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    file_id = {"012018.csv", "fingerprint"}
    vehicle = %Vehicle{drive_state: %Drive{timestamp: 1_514_802_540_000}}

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{file_id, Stream.map([{:vehicle, vehicle, :row_2}], & &1)}],
       date_limit: ~U[2018-01-01 10:30:00Z],
       pid: self()}
    )

    assert {:ok, ^vehicle} = FakeApi.get_vehicle(name, 1)
    assert {:error, :import_complete} = FakeApi.get_vehicle(name, 1)
    assert [{:done, ^file_id}, :done] = mailbox()
  end

  test "finishes cleanly when the final event stream is empty" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    file_id = {"TeslaFi12018.csv", "fingerprint"}

    child_spec =
      Supervisor.child_spec(
        {FakeApi,
         name: name,
         event_streams: [{file_id, Stream.map([], & &1)}],
         date_limit: ~U[2100-01-01 00:00:00Z],
         pid: self()},
        restart: :temporary
      )

    fake_api = start_supervised!(child_spec)
    ref = Process.monitor(fake_api)
    next_fetch = Task.async(fn -> FakeApi.get_vehicle(name, 1) end)

    assert_receive {:done, ^file_id}, 1000
    assert_receive :done, 1000
    refute_receive {:DOWN, ^ref, :process, ^fake_api, _reason}
    assert %{finished?: true, waiters: waiters} = :sys.get_state(name)
    assert :queue.is_empty(waiters)
    assert {:error, :import_complete} = Task.await(next_fetch, 1000)
    assert {:error, :import_complete} = FakeApi.get_vehicle(name, 1)
  end

  test "the data fetch after an online check reads the checked row, and only once" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    checked = %Vehicle{state: "online", drive_state: %Drive{timestamp: 1}}
    next = %Vehicle{state: "online", drive_state: %Drive{timestamp: 2}}

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [
         {"012018.csv", Stream.map([{:vehicle, checked, :row_2}, {:vehicle, next, :row_3}], & &1)}
       ],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert {:ok, ^checked} = FakeApi.get_vehicle(name, 1)
    assert {:ok, ^checked} = FakeApi.get_vehicle_with_state(name, 1)
    assert {:ok, ^next} = FakeApi.get_vehicle_with_state(name, 1)
  end

  test "an asleep check takes its row, and the wake-up's check and data fetch share the next" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    asleep = %Vehicle{state: "asleep", drive_state: %Drive{timestamp: 1}}
    woken = %Vehicle{state: "online", drive_state: %Drive{timestamp: 2}}
    next = %Vehicle{state: "online", drive_state: %Drive{timestamp: 3}}
    rows = [{:vehicle, asleep, :row_2}, {:vehicle, woken, :row_3}, {:vehicle, next, :row_4}]

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"012018.csv", Stream.map(rows, & &1)}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert {:ok, ^asleep} = FakeApi.get_vehicle(name, 1)
    assert {:ok, ^woken} = FakeApi.get_vehicle(name, 1)
    assert {:ok, ^woken} = FakeApi.get_vehicle_with_state(name, 1)
    assert {:ok, ^next} = FakeApi.get_vehicle(name, 1)
  end

  test "a data fetch reads only the online check right before it" do
    name = :"fake_api_#{System.unique_integer([:positive])}"
    superseded = %Vehicle{state: "online", drive_state: %Drive{timestamp: 1}}
    checked = %Vehicle{state: "online", drive_state: %Drive{timestamp: 2}}
    rows = [{:vehicle, superseded, :row_2}, {:vehicle, checked, :row_3}]

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"012018.csv", Stream.map(rows, & &1)}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    assert {:ok, ^superseded} = FakeApi.get_vehicle(name, 1)
    assert {:ok, ^checked} = FakeApi.get_vehicle(name, 1)
    assert {:ok, ^checked} = FakeApi.get_vehicle_with_state(name, 1)
    assert {:error, :import_complete} = FakeApi.get_vehicle_with_state(name, 1)
  end

  test "releases queued callers when the import aborts" do
    name = :"fake_api_#{System.unique_integer([:positive])}"

    stream =
      Stream.map([:event], fn _event ->
        throw(:vehicle_changed)
      end)

    start_supervised!(
      {FakeApi,
       name: name,
       event_streams: [{"TeslaFi12018.csv", stream}],
       date_limit: ~U[2100-01-01 00:00:00Z],
       pid: self()}
    )

    caller = Task.async(fn -> FakeApi.get_vehicle(name, 1) end)

    assert_receive {:import_aborted, :vehicle_changed}, 1000
    assert {:error, :import_complete} = Task.await(caller, 1000)
    assert %{finished?: true, waiters: waiters} = :sys.get_state(name)
    assert :queue.is_empty(waiters)
    assert {:error, :import_complete} = FakeApi.get_vehicle_with_state(name, 1)
  end

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end
end
