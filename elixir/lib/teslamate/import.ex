defmodule TeslaMate.Import do
  use GenStateMachine

  require Logger

  alias TeslaMate.Settings.CarSettings
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.{Vehicles, Repair, Log}
  alias TeslaMate.Log.{Car, ChargingProcess, Drive, State}

  alias __MODULE__.{
    Status,
    RowValidator,
    RejectedRow,
    RejectionReport,
    Checkpoint,
    Run,
    FakeApi,
    CSV
  }

  defstruct(
    path: nil,
    source_key: nil,
    files: [],
    timezone: :utc,
    error: nil,
    completed: MapSet.new(),
    rejection_report: %RejectionReport{},
    run_id: nil,
    run_timezone: nil,
    run_car_id: nil,
    date_limit: nil,
    date_limit_captured: false,
    car: nil,
    pids: %{},
    # The source row of the last storage failure: a second one at the same row
    # aborts the import instead of restarting the vehicle process again.
    storage_failure_row: nil,
    deps: %{}
  )

  alias __MODULE__, as: Data

  defmodule Status do
    defstruct(
      state: :idle,
      message: nil,
      files: [],
      rejected_rows: 0,
      rejection_examples: [],
      rejection_examples_truncated: false,
      rejection_example_limit: RejectionReport.max_examples(),
      date_limit_row: nil,
      resume_timezone: nil
    )

    def into(
          state,
          %Data{
            files: files,
            completed: completed,
            rejection_report: %RejectionReport{} = report,
            run_timezone: run_timezone
          }
        ) do
      files =
        Enum.map(files, fn file ->
          complete = MapSet.member?(completed, Checkpoint.file_id(file))

          file
          |> Map.drop([:fingerprint])
          |> Map.put(:complete, complete)
        end)

      status = %__MODULE__{
        files: files,
        rejected_rows: report.count,
        rejection_examples: report.examples,
        rejection_examples_truncated: RejectionReport.truncated?(report),
        date_limit_row: report.date_limit_row,
        resume_timezone: run_timezone
      }

      case state do
        {:error, reason} -> %__MODULE__{status | state: :error, message: reason}
        state when is_atom(state) -> %__MODULE__{status | state: state}
      end
    end
  end

  @name __MODULE__
  @topic "#{@name}/state"
  @process_stop_timeout 5_000

  def start_link(opts) do
    GenStateMachine.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))
  end

  def run(timezone), do: GenStateMachine.call(@name, {:run, timezone})
  def running?, do: GenStateMachine.call(@name, :running?)
  def enabled?, do: is_pid(Process.whereis(@name))
  def valid_file_name?(fname), do: parse_fname(fname) != nil
  def get_status, do: GenStateMachine.call(@name, :get_status)
  def reload_directory, do: GenStateMachine.call(@name, :reload_directory)
  def discard_interrupted_run, do: GenStateMachine.call(@name, :discard_interrupted_run)
  def subscribe, do: Phoenix.PubSub.subscribe(TeslaMate.PubSub, @topic)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(opts, :directory)

    {:ok, :idle, %Data{path: path, source_key: Checkpoint.source_key(path)},
     {:next_event, :internal, :read_directory}}
  end

  ## Calls

  @impl true
  def handle_event({:call, from}, {:run, tz}, :idle, %Data{} = data) do
    case prepare_run(data, tz) do
      {:ok, data} ->
        {:next_state, :running, data,
         [
           {:reply, from, :ok},
           {:next_event, :internal, :broadcast},
           {:next_event, :internal, :import}
         ]}

      {:error, reason} ->
        {:keep_state_and_data, {:reply, from, {:error, reason}}}
    end
  end

  def handle_event({:call, from}, {:run, _tz}, _, _data) do
    {:keep_state_and_data, {:reply, from, {:error, :not_allowed}}}
  end

  def handle_event({:call, from}, :running?, state, _data) do
    {:keep_state_and_data, {:reply, from, state == :running}}
  end

  def handle_event({:call, from}, :get_status, state, data) do
    {:keep_state_and_data, {:reply, from, Status.into(state, data)}}
  end

  def handle_event(
        {:call, from},
        :discard_interrupted_run,
        :idle,
        %Data{run_id: run_id} = data
      )
      when is_integer(run_id) do
    discard_run(from, data)
  end

  def handle_event(
        {:call, from},
        :discard_interrupted_run,
        {:error, _reason},
        %Data{run_id: run_id} = data
      )
      when is_integer(run_id) do
    discard_run(from, data)
  end

  def handle_event({:call, from}, :discard_interrupted_run, _state, _data) do
    {:keep_state_and_data, {:reply, from, {:error, :not_allowed}}}
  end

  def handle_event({:call, from}, :reload_directory, _state, _data) do
    {:keep_state_and_data, [{:reply, from, :ok}, {:next_event, :internal, :read_directory}]}
  end

  ## Internal

  def handle_event(:internal, :broadcast, state, data) do
    :ok = Phoenix.PubSub.broadcast(TeslaMate.PubSub, @topic, Status.into(state, data))
    :keep_state_and_data
  end

  def handle_event(
        :internal,
        :read_directory,
        :idle,
        %Data{path: path, source_key: source_key} = data
      ) do
    case File.ls(path) do
      {:error, reason} ->
        {:next_state, {:error, reason}, data, {:next_event, :internal, :broadcast}}

      {:ok, names} ->
        :ok = Checkpoint.cleanup_unreachable_runs(source_key)

        case build_files(path, names) do
          {:ok, files} ->
            data = restore_active_run(%Data{data | files: files})
            {:keep_state, data, {:next_event, :internal, :broadcast}}

          {:error, reason} ->
            {:next_state, {:error, reason}, data, {:next_event, :internal, :broadcast}}
        end
    end
  end

  def handle_event(:internal, :read_directory, _state, _data) do
    :keep_state_and_data
  end

  def handle_event(:internal, :import, :running, %Data{files: files} = data) do
    pending = Enum.reject(files, &completed_file?(data, &1))
    Logger.info("Importing #{length(pending)} of #{length(files)} file(s) ...")

    cond do
      pending == [] ->
        complete_resumed_run(data)

      is_integer(data.run_car_id) ->
        data.run_car_id
        |> Log.get_car!()
        |> import_car()
        |> then(&start_import(data, &1))

      true ->
        case create_event_streams(data) do
          {:error, reason} ->
            {:next_state, {:error, reason}, data, {:next_event, :internal, :broadcast}}

          {:ok, streams} ->
            case create_car(streams, data.run_id) do
              {:error, reason, _rejection_report} ->
                report = Checkpoint.rejection_report(data.run_id, current_file_ids(data))
                data = %Data{data | rejection_report: report}

                {:next_state, {:error, reason}, data, {:next_event, :internal, :broadcast}}

              {:ok, car} ->
                :ok = Checkpoint.set_car(data.run_id, car.id)
                report = Checkpoint.rejection_report(data.run_id, current_file_ids(data))

                start_import(
                  %Data{data | run_car_id: car.id, rejection_report: report},
                  car
                )
            end
        end
    end
  end

  ## Info

  def handle_event(:info, {:rejected_row, %RejectedRow{} = rejected_row}, _state, data) do
    {:keep_state, record_rejection(data, rejected_row)}
  end

  # The FakeApi stopped at the first row at or after date_limit, before the
  # data TeslaMate already has: that row and every row after it are left out.
  # It is stored as a rejection, once per run, but reported apart from the
  # rejected rows as the report's date_limit_row.
  def handle_event(
        :info,
        {:date_limit_reached, {path, row_number, fingerprint}},
        _state,
        %Data{run_id: run_id, rejection_report: report} = data
      ) do
    rejected_row = RejectedRow.new(path, row_number, :date_limit_reached, [], fingerprint)
    _ = Checkpoint.record_rejection(run_id, rejected_row)

    {:keep_state,
     %Data{data | rejection_report: RejectionReport.put_date_limit_row(report, rejected_row)}}
  end

  def handle_event(
        :info,
        {:done, file_id},
        :running,
        %Data{run_id: run_id, completed: completed} = data
      ) do
    :ok = Checkpoint.complete_file(run_id, file_id)
    :ok = Repair.trigger_run()

    {:keep_state, %Data{data | completed: MapSet.put(completed, file_id)},
     {:next_event, :internal, :broadcast}}
  end

  def handle_event(:info, :done, :running, %Data{car: car, pids: %{api: api, veh: veh}} = data) do
    vehicle = stop_vehicle(veh)
    row = last_served_row(api)
    :ok = GenServer.stop(api, :normal)

    data
    |> close_open_sessions(vehicle, car, row)
    |> complete_run(car)
  end

  def handle_event(
        :info,
        {:import_aborted, reason},
        :running,
        %Data{pids: %{api: api, veh: veh}} = data
      ) do
    vehicle = stop_vehicle(veh)
    row = last_served_row(api)
    :ok = GenServer.stop(api, :normal)
    data = close_open_sessions(data, vehicle, data.car, row)

    {:next_state, {:error, reason}, %Data{data | pids: %{}}, {:next_event, :internal, :broadcast}}
  end

  def handle_event(:info, {:EXIT, _from, :normal}, _state, _data), do: :keep_state_and_data
  def handle_event(:info, {:EXIT, _from, :killed}, _state, _data), do: :keep_state_and_data

  # A value the database cannot store, such as the duration of a drive that
  # stayed open for months, crashed the vehicle process. RowValidator rejects
  # row values beyond their column, so the value derives from the session the
  # import wrote: that session is removed and the row it was processing is
  # skipped instead of aborting the import. Without such a session to remove,
  # the failure has another cause and the import aborts.
  def handle_event(
        :info,
        {:EXIT, veh, {%DBConnection.EncodeError{}, _stacktrace} = reason},
        :running,
        %Data{pids: %{veh: veh, api: api}, car: car, date_limit: date_limit} = data
      ) do
    with {_path, _row_number, _fingerprint} = row when row != data.storage_failure_row <-
           FakeApi.last_served_row(api),
         {:ok, [_ | _] = removed} <- Log.delete_open_sessions_before(car, date_limit) do
      skip_unstorable_session(data, row, reason, removed)
    else
      _never_served_failed_again_or_no_session ->
        abort_import(data, veh, reason)
    end
  end

  def handle_event(:info, {:EXIT, from, reason}, _state, data) do
    abort_import(data, from, reason)
  end

  ## Private

  defp prepare_run(%Data{files: []}, _timezone), do: {:error, :no_files}

  defp prepare_run(%Data{source_key: source_key} = data, timezone) do
    case Checkpoint.get_active_run(source_key) do
      nil ->
        with {:ok, %Run{} = run} <- Checkpoint.start_run(source_key, timezone) do
          {:ok, apply_run(data, run)}
        end

      %Run{} = run ->
        {:ok, apply_run(data, run)}
    end
  end

  defp apply_run(%Data{} = data, %Run{} = run) do
    completed = Checkpoint.completed_files(run.id)
    report = Checkpoint.rejection_report(run.id, current_file_ids(data))

    %Data{
      data
      | timezone: run.timezone,
        completed: completed,
        rejection_report: report,
        run_id: run.id,
        run_timezone: run.timezone,
        run_car_id: run.car_id,
        date_limit: run.date_limit,
        date_limit_captured: run.date_limit_captured
    }
  end

  defp restore_active_run(%Data{source_key: source_key} = data) do
    case Checkpoint.get_active_run(source_key) do
      %Run{} = run ->
        data
        |> apply_run(run)
        |> close_interrupted_sessions()

      nil ->
        data
        |> clear_run()
        |> restore_last_completed_report()
    end
  end

  defp clear_run(%Data{} = data) do
    %Data{
      data
      | completed: MapSet.new(),
        rejection_report: %RejectionReport{},
        run_id: nil,
        run_timezone: nil,
        run_car_id: nil,
        date_limit: nil,
        date_limit_captured: false,
        car: nil,
        pids: %{},
        storage_failure_row: nil
    }
  end

  defp discard_run(from, %Data{run_id: run_id} = data) do
    :ok = Checkpoint.abandon_run(run_id)

    {:next_state, :idle, clear_run(data),
     [{:reply, from, :ok}, {:next_event, :internal, :broadcast}]}
  end

  defp abort_import(%Data{} = data, exited_pid, reason) do
    Logger.warning("Import failed: #{inspect(reason, pretty: true)}")

    {:next_state, {:error, reason}, stop_import_processes(data, exited_pid),
     {:next_event, :internal, :broadcast}}
  end

  # Reports the row whose session was removed and continues with the next row
  # in a new vehicle process. Only sessions dated before date_limit were
  # removed: the import wrote them, while an open session TeslaMate logged
  # itself lies after it.
  defp skip_unstorable_session(
         %Data{car: car} = data,
         {path, row_number, fingerprint} = row,
         {%DBConnection.EncodeError{} = error, _stacktrace},
         removed
       ) do
    Logger.warning(
      "Skipped row #{row_number} of #{Path.basename(path)}: " <>
        "#{Exception.message(error)} Removed #{describe_removed_sessions(removed)}."
    )

    rejected_row = RejectedRow.new(path, row_number, :unstorable_session, [], fingerprint)
    {:ok, veh} = start_vehicle(car)

    data = record_rejection(data, rejected_row)

    {:keep_state, %Data{data | pids: %{data.pids | veh: veh}, storage_failure_row: row},
     {:next_event, :internal, :broadcast}}
  end

  defp describe_removed_sessions(removed) do
    Enum.map_join(removed, ", ", fn
      {:drive, id, positions} ->
        "the open drive #{id} with #{positions} position(s)"

      {:charging_process, id, charges} ->
        "the open charging process #{id} with #{charges} charge(s)"
    end)
  end

  defp record_rejection(
         %Data{run_id: run_id, rejection_report: report} = data,
         %RejectedRow{} = rejected_row
       ) do
    case Checkpoint.record_rejection(run_id, rejected_row) do
      :inserted -> %Data{data | rejection_report: RejectionReport.record(report, rejected_row)}
      :existing -> data
    end
  end

  # The vehicle process stops before the processes it depends on: one that
  # waits on the FakeApi would otherwise exit with a call error first, which
  # would abort the import again with that reason.
  defp stop_import_processes(%Data{pids: pids} = data, exited_pid) do
    vehicle =
      case Map.get(pids, :veh) do
        nil -> :not_started
        ^exited_pid -> :down
        veh -> stop_vehicle(veh)
      end

    row =
      case Map.get(pids, :api) do
        nil -> nil
        ^exited_pid -> nil
        api -> last_served_row(api)
      end

    pids
    |> Map.delete(:veh)
    |> Map.values()
    |> Enum.reject(&(&1 == exited_pid))
    |> Enum.filter(&Process.alive?/1)
    |> Enum.each(&Process.exit(&1, :kill))

    data = close_open_sessions(data, vehicle, data.car, row)

    %Data{data | pids: %{}}
  end

  # Kills the vehicle process and waits until it is down, so that no write of
  # it lands after the sessions it left open are closed. Without a process,
  # none runs.
  defp stop_vehicle(nil), do: :down

  defp stop_vehicle(veh) when is_pid(veh) do
    ref = Process.monitor(veh)
    true = Process.exit(veh, :kill)

    receive do
      {:DOWN, ^ref, :process, ^veh, _reason} ->
        :down
    after
      @process_stop_timeout ->
        Process.demonitor(ref, [:flush])

        Logger.warning(
          "Timed out waiting for the import vehicle process to stop; " <>
            "the sessions it left open stay open"
        )

        :timeout
    end
  end

  # The source row of the vehicle event the FakeApi served last, read once
  # the vehicle process is down, so that no row follows it; nil if it served
  # none or is down itself.
  defp last_served_row(api) do
    FakeApi.last_served_row(api)
  catch
    :exit, _reason -> nil
  end

  # An import that went down with its run, as the Import process or TeslaMate
  # crashed or stopped, left the sessions of its vehicle process open. They
  # are closed when the run is restored, whether it is resumed or discarded
  # then. No vehicle process ran before the run captured its date_limit.
  # Without a FakeApi there is no source row to report a removal under, so a
  # session the database cannot store closed stays open (see
  # close_open_session/2).
  defp close_interrupted_sessions(%Data{run_car_id: car_id, date_limit_captured: true} = data)
       when is_integer(car_id) do
    car = Log.get_car!(car_id)
    vehicle = car |> vehicle_name() |> Process.whereis() |> stop_vehicle()

    close_open_sessions(data, vehicle, car, nil)
  end

  defp close_interrupted_sessions(%Data{} = data), do: data

  # Closes the drives and completes the charging processes the vehicle
  # process left open once it is down, as it would have done itself: a
  # session takes the dates of its first and last position or charge. Only
  # sessions dated before date_limit are closed: the import wrote them, while
  # an open session TeslaMate logged itself lies after it. Every session
  # removed is reported under row, the source row the FakeApi served last.
  # Repair looks up the addresses of the closed sessions now instead of on
  # its next scheduled run.
  defp close_open_sessions(%Data{date_limit: date_limit} = data, :down, %Car{} = car, row) do
    outcomes =
      car
      |> Log.list_open_sessions_before(date_limit)
      |> Enum.map(&close_open_session(&1, row))

    if :closed in outcomes, do: :ok = Repair.trigger_run()

    report_removed_sessions(data, row, for({:removed, removed} <- outcomes, do: removed))
  end

  defp close_open_sessions(%Data{} = data, _not_down, _car, _row), do: data

  # Several sessions removed under one row give one rejection, as
  # record_rejection/2 records a row once.
  defp report_removed_sessions(%Data{} = data, _row, []), do: data

  defp report_removed_sessions(%Data{} = data, {path, row_number, fingerprint}, _removed) do
    record_rejection(
      data,
      RejectedRow.new(path, row_number, :unstorable_session, [], fingerprint)
    )
  end

  # A run completes only when no session of the import is left open. Else it
  # stays active and the import fails as an abort does, so that the next
  # restore of the run tries to close them again; completing the current
  # state belongs to the completion and waits for it, too.
  defp complete_run(%Data{} = data, %Car{} = car) do
    if sessions_left_open?(data, car) do
      Logger.warning("Import not completed: sessions of the import could not be closed")

      {:next_state, {:error, :sessions_left_open}, %Data{data | pids: %{}},
       {:next_event, :internal, :broadcast}}
    else
      Logger.info("Import complete!")

      :ok = Log.complete_current_state(car)
      :ok = Log.create_current_state(car)
      :ok = Repair.trigger_run()
      :ok = Checkpoint.complete_run(data.run_id)

      {:next_state, :complete, data, {:next_event, :internal, :broadcast}}
    end
  end

  defp sessions_left_open?(%Data{date_limit_captured: false}, _car), do: false

  defp sessions_left_open?(%Data{date_limit: date_limit}, %Car{} = car),
    do: Log.list_open_sessions_before(car, date_limit) != []

  # A session the database cannot store closed, such as one open for months
  # whose duration exceeds its column, is removed, as when the vehicle
  # process fails to close it during the import, and reported under the
  # source row the FakeApi served last. Without such a row it stays open, as
  # does a session the database rejects otherwise: closing never crashes the
  # Import process, whose restore of an interrupted run would crash again on
  # every start, and complete_run/2 keeps the run active while a session is
  # left open, so that the next restore tries again.
  defp close_open_session(session, row) do
    case close_session(session) do
      {:ok, _session} -> :closed
      {:error, reason} -> keep_open_session(session, reason)
    end
  rescue
    error in DBConnection.EncodeError ->
      remove_unstorable_session(session, error, row)

    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      keep_open_session(session, error)
  end

  defp remove_unstorable_session(session, %DBConnection.EncodeError{} = error, nil) do
    keep_open_session(session, error)
  end

  # Nothing else writes the import's sessions once its vehicle process is
  # down, so a session that is no longer open was closed before the failure:
  # Log.complete_charging_process/1 stores the charging process before it
  # recalculates the car's efficiency.
  defp remove_unstorable_session(session, %DBConnection.EncodeError{} = error, _row) do
    case Log.delete_open_session(session) do
      {:ok, {_kind, _id, _rows} = removed} ->
        Logger.warning(
          "Removed #{describe_removed_sessions([removed])}: #{Exception.message(error)}"
        )

        {:removed, removed}

      {:ok, nil} ->
        :closed

      {:error, reason} ->
        keep_open_session(session, reason)
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      keep_open_session(session, error)
  end

  defp close_session(%Drive{} = drive), do: Log.close_drive(drive)
  defp close_session(%ChargingProcess{} = cproc), do: Log.complete_charging_process(cproc)

  defp keep_open_session(session, reason) do
    Logger.error(
      "Could not close the open #{describe_session(session)}: #{inspect(reason, pretty: true)}"
    )

    :kept
  end

  defp describe_session(%Drive{id: id}), do: "drive #{id}"
  defp describe_session(%ChargingProcess{id: id}), do: "charging process #{id}"

  defp restore_last_completed_report(%Data{source_key: source_key} = data) do
    case Checkpoint.get_last_completed_run(source_key) do
      %Run{id: run_id} ->
        %Data{
          data
          | rejection_report: Checkpoint.rejection_report(run_id, current_file_ids(data))
        }

      nil ->
        data
    end
  end

  defp build_files(path, names) do
    # Content hashing is deliberately paid before status restoration. Size or mtime shortcuts
    # could mark replaced files complete, and completed-run reports use the same identity.
    names
    |> Enum.map(fn name -> %{date: parse_fname(name), path: Path.join([path, name])} end)
    |> Enum.reject(fn %{date: date} -> is_nil(date) end)
    |> Enum.reduce_while({:ok, []}, fn %{path: file_path} = file, {:ok, files} ->
      case Checkpoint.file_fingerprint(file_path) do
        {:ok, fingerprint} ->
          {:cont, {:ok, [Map.put(file, :fingerprint, fingerprint) | files]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, files} ->
        {:ok, Enum.sort_by(files, fn %{date: date, path: file_path} -> {date, file_path} end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp current_file_ids(%Data{files: files}), do: Enum.map(files, &Checkpoint.file_id/1)

  defp completed_file?(%Data{completed: completed}, file) do
    MapSet.member?(completed, Checkpoint.file_id(file))
  end

  defp import_car(%Car{} = car) do
    settings = %CarSettings{
      suspend_min: 0,
      suspend_after_idle_min: 99999,
      use_streaming_api: false,
      enabled: true
    }

    %Car{car | settings: settings}
  end

  defp original_date_limit(%Data{date_limit_captured: true} = data, _car) do
    {data.date_limit, data}
  end

  defp original_date_limit(%Data{run_id: run_id} = data, %Car{} = car) do
    date_limit =
      with %State{start_date: date} <- Log.get_earliest_state(car) do
        date
      end

    :ok = Checkpoint.capture_date_limit(run_id, date_limit)

    {date_limit,
     %Data{data | date_limit: date_limit, date_limit_captured: true, run_car_id: car.id}}
  end

  # All files were imported before the run was resumed. Restore tried to
  # close the sessions the import left open already; this tries again before
  # the run completes.
  defp complete_resumed_run(%Data{run_car_id: car_id} = data) when is_integer(car_id) do
    Logger.info("Completing the import after restoring file checkpoints")

    car = car_id |> Log.get_car!() |> import_car()

    %Data{data | car: car}
    |> close_interrupted_sessions()
    |> complete_run(car)
  end

  defp complete_resumed_run(%Data{run_id: run_id} = data) do
    Logger.info("Import complete after restoring file checkpoints")

    :ok = Repair.trigger_run()
    :ok = Checkpoint.complete_run(run_id)

    {:next_state, :complete, data, {:next_event, :internal, :broadcast}}
  end

  defp start_import(%Data{} = data, %Car{} = car) do
    case create_event_streams(data, car) do
      {:ok, streams} ->
        start_import(data, car, streams)

      {:error, reason} ->
        {:next_state, {:error, reason}, data, {:next_event, :internal, :broadcast}}
    end
  end

  defp start_import(%Data{} = data, %Car{} = car, streams) do
    :ok = Log.complete_current_state(car)

    {date_limit, data} = original_date_limit(data, car)

    {:ok, api} =
      FakeApi.start_link(
        name: api_name(car),
        event_streams: streams,
        date_limit: date_limit,
        pid: self()
      )

    {:ok, veh} = start_vehicle(car)

    {:keep_state, %Data{data | car: car, pids: %{veh: veh, api: api}},
     {:next_event, :internal, :broadcast}}
  end

  defp start_vehicle(%Car{} = car) do
    Vehicle.start_link(
      name: vehicle_name(car),
      car: car,
      import?: true,
      deps_api: {FakeApi, api_name(car)}
    )
  end

  defp vehicle_name(%Car{name: name}), do: :"import_#{name}"
  defp api_name(%Car{name: name}), do: :"api_#{name}"

  defp parse_fname(name) do
    case name do
      <<m::binary-size(2), y::binary-size(4), ".csv"::bitstring>> ->
        parse_date(y, m)

      <<"TeslaFi"::bitstring, m::binary-size(2), y::binary-size(4), ".csv"::bitstring>> ->
        parse_date(y, m)

      <<"TeslaFi"::bitstring, m::binary-size(1), y::binary-size(4), ".csv"::bitstring>> ->
        parse_date(y, m)

      _ ->
        nil
    end
  end

  defp parse_date(year, month) do
    with {year, ""} <- Integer.parse(year),
         {month, ""} <- Integer.parse(month) do
      [year, month]
    else
      _ -> nil
    end
  end

  defp create_event_streams(
         %Data{files: files, timezone: tz, completed: completed},
         car \\ nil
       ) do
    alias TeslaApi.Vehicle.State.Drive
    alias TeslaApi.Vehicle, as: Veh

    try do
      event_streams =
        files
        |> Enum.reject(fn file -> MapSet.member?(completed, Checkpoint.file_id(file)) end)
        |> Enum.sort_by(fn %{date: date, path: path} -> {date, path} end)
        |> Enum.map(fn %{path: path, fingerprint: fingerprint} = file ->
          path
          |> File.stream!(read_ahead: 64 * 4096)
          |> CSV.parse()
          |> case do
            {:error, :unsupported_delimiter} ->
              raise "Unsupported delimiter"

            {:error, :no_contents} ->
              {Checkpoint.file_id(file), Stream.map([], & &1)}

            {:ok, rows} ->
              stream =
                rows
                |> Task.async_stream(
                  fn
                    {:ok, row_number, row} ->
                      case RowValidator.parse(row, tz) do
                        {:ok, vehicle} ->
                          classify_vehicle(vehicle, car, {path, row_number, fingerprint})

                        {:error, reason, fields} ->
                          {:reject,
                           RejectedRow.new(path, row_number, reason, fields, fingerprint)}
                      end

                    {:error, row_number, reason, fields} ->
                      {:reject, RejectedRow.new(path, row_number, reason, fields, fingerprint)}
                  end,
                  timeout: :infinity,
                  ordered: true
                )
                |> Stream.map(fn {:ok, event} -> event end)
                |> Stream.filter(fn
                  {:reject, %RejectedRow{}} ->
                    true

                  {:vehicle, %Veh{state: "unknown"}, _row} ->
                    false

                  {:vehicle, %Veh{drive_state: %Drive{timestamp: nil}}, _row} ->
                    false

                  {:vehicle_changed, %Veh{} = v} ->
                    Logger.warning(
                      "'#{path}' contains data for more than one vehicle: #{car.name}" <>
                        " -> #{v.display_name}!"
                    )

                    throw(:vehicle_changed)

                  {:vehicle, %Veh{state: "online", drive_state: %Drive{} = d}, _row} ->
                    d.latitude != nil and d.longitude != nil

                  {:vehicle, %Veh{}, _row} ->
                    true
                end)

              {Checkpoint.file_id(file), stream}
          end
        end)

      {:ok, event_streams}
    rescue
      e in File.Error -> {:error, e.reason}
      e -> {:error, e}
    end
  end

  # Each vehicle event carries its source row {path, row_number, fingerprint},
  # so that a row the vehicle process fails to store can be reported.
  defp classify_vehicle(vehicle, nil, row), do: {:vehicle, vehicle, row}

  defp classify_vehicle(
         %TeslaApi.Vehicle{vin: vin, vehicle_id: vehicle_id} = vehicle,
         %Car{} = car,
         {path, row_number, fingerprint} = row
       ) do
    # Some TeslaFi variants omit VINs and use a configured vehicle ID fallback. A differing
    # VIN and vehicle ID together establish a change; a lone VIN conflict is quarantined.
    cond do
      vin == nil or vin == car.vin ->
        {:vehicle, vehicle, row}

      vehicle_id != nil and vehicle_id != car.vid ->
        {:vehicle_changed, vehicle}

      true ->
        {:reject, RejectedRow.new(path, row_number, :vehicle_conflict, [], fingerprint)}
    end
  end

  defp create_car(streams, run_id), do: create_car(streams, run_id, %RejectionReport{})

  defp create_car([], _run_id, %RejectionReport{} = report),
    do: {:error, :vehicle_data_incomplete, report}

  defp create_car(
         [{_file, %Stream{} = stream} | rest],
         run_id,
         %RejectionReport{} = report
       ) do
    alias TeslaApi.Vehicle, as: Veh

    stream
    |> Enum.reduce_while(report, fn
      {:vehicle, %Veh{} = vehicle, _row}, _report
      when vehicle.vin != nil and vehicle.vehicle_id != nil and vehicle.id != nil ->
        {:halt, {:vehicle, vehicle}}

      {:vehicle, %Veh{}, _row}, report ->
        {:cont, report}

      {:reject, %RejectedRow{} = rejected_row}, report ->
        _ = Checkpoint.record_rejection(run_id, rejected_row)
        {:cont, RejectionReport.record(report, rejected_row)}
    end)
    |> case do
      %RejectionReport{} = report ->
        create_car(rest, run_id, report)

      {:vehicle, vehicle} ->
        car = Vehicles.create_or_update!(vehicle)

        {:ok, import_car(car)}
    end
  end
end
