defmodule TeslaMate.Characterization.Import do
  @moduledoc """
  The `csv_import` scenario kind of the characterization harness: seeds
  TeslaMate's own data if the scenario declares it, runs the production
  `TeslaMate.Import` on a directory of CSV files and returns the
  car and the source key of its run with its canonical outcome; the harness
  captures the persisted rows. The format, the capture and the invariants
  are documented in the harness moduledoc (`TeslaMate.Characterization`,
  "CSV import scenarios").
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised: 1, stop_supervised: 1]

  alias TeslaMate.{Import, Log, Repo}
  alias TeslaMate.Import.{Checkpoint, RejectedRow, Status}
  alias TeslaMate.Log.State

  @import_fixtures_dir Path.expand("../fixtures/import", __DIR__)

  @settle_deadline_ms 30_000
  @down_deadline_ms 5_000

  @doc false
  def import_fixtures_dir, do: @import_fixtures_dir

  @doc false
  def scenario!(%{"csv_import" => spec} = input) do
    case Map.keys(input) -- ["description", "csv_import", "inject", "seed"] do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "a csv_import scenario takes only description, csv_import, inject and seed, " <>
                "got keys #{inspect(unknown)}"
    end

    inject = inject!(Map.get(input, "inject"))
    seed = seed!(Map.get(input, "seed"))

    case spec do
      %{"directory" => directory, "timezone" => timezone} = spec
      when map_size(spec) == 2 and is_binary(directory) and is_binary(timezone) ->
        path = Path.join(@import_fixtures_dir, directory)

        unless directory in fixture_directories() do
          raise ArgumentError,
                "csv_import.directory names a directory under test/fixtures/import, " <>
                  "got #{inspect(directory)}"
        end

        %{path: path, timezone: timezone, inject: inject, seed: seed}

      other ->
        raise ArgumentError,
              ~s(csv_import takes {"directory": <name>, "timezone": <tz>}, ) <>
                "got #{inspect(other)}"
    end
  end

  # A name listed in the fixture root: "", "." or a path never is.
  defp fixture_directories do
    @import_fixtures_dir
    |> File.ls!()
    |> Enum.filter(&File.dir?(Path.join(@import_fixtures_dir, &1)))
  end

  # The faults the harness injects: a closed set, like the repairs. The
  # import calls its neighbours by module name (Vehicles, Log, Checkpoint), so
  # there is no process to stand in for; the database is the seam the harness
  # controls. car_insert_error makes inserting a car raise inside the import
  # process, before any vehicle runs — a crash at a fixed point with a fixed
  # reason, independent of the data.
  defp inject!(nil), do: nil
  defp inject!("car_insert_error"), do: :car_insert_error

  defp inject!(other) do
    raise ArgumentError, ~s(unsupported inject #{inspect(other)} — allowed: "car_insert_error")
  end

  @fault "characterization_injected_fault"

  # Inside the test's sandbox transaction: the DDL is rolled back with it.
  defp inject_fault(nil), do: :ok

  defp inject_fault(:car_insert_error) do
    Repo.query!("""
    CREATE OR REPLACE FUNCTION #{@fault}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'characterization: injected fault'; END
    $$
    """)

    Repo.query!(
      "CREATE TRIGGER #{@fault} BEFORE INSERT ON cars FOR EACH ROW EXECUTE FUNCTION #{@fault}()"
    )

    :ok
  end

  # Removed after each replay, so the second record run installs it afresh.
  defp remove_fault(nil), do: :ok

  defp remove_fault(:car_insert_error) do
    Repo.query!("DROP TRIGGER #{@fault} ON cars")
    Repo.query!("DROP FUNCTION #{@fault}()")
    :ok
  end

  # TeslaMate's own data before the import, through the same seam as the
  # faults: the car TeslaMate already logs and the states it logged for it.
  # The earliest of them is the date_limit the import captures. The keys are
  # checked statically against the schemas, so a typo raises before any
  # replay.
  @seed_car_fields TeslaMate.Log.Car.__schema__(:fields) --
                     [:id, :settings_id, :inserted_at, :updated_at]

  @seed_state_fields State.__schema__(:fields) -- [:id, :car_id]

  defp seed!(nil), do: nil

  defp seed!(%{"car" => car, "states" => states} = seed) when map_size(seed) == 2 do
    %{car: seed_row!(car, @seed_car_fields, "seed.car"), states: seed_states!(states)}
  end

  defp seed!(other) do
    raise ArgumentError, ~s(seed takes {"car": {...}, "states": [...]}, got #{inspect(other)})
  end

  defp seed_states!([_ | _] = states),
    do: Enum.map(states, &seed_row!(&1, @seed_state_fields, "seed.states"))

  defp seed_states!(other) do
    raise ArgumentError, "seed.states takes a non-empty list of rows, got #{inspect(other)}"
  end

  defp seed_row!(%{} = row, fields, section) do
    Map.new(row, fn {key, value} ->
      case Enum.find(fields, &(Atom.to_string(&1) == key)) do
        nil ->
          raise ArgumentError,
                "unknown field #{inspect(key)} in #{section} — allowed: #{inspect(fields)}"

        field ->
          {field, value}
      end
    end)
  end

  defp seed_row!(other, _fields, section) do
    raise ArgumentError, "#{section} takes a row, got #{inspect(other)}"
  end

  # Inside the test's sandbox transaction, through the production changesets:
  # Log.create_car/1, and State.changeset/2 for the states, since Log has no
  # whole-row insert for a state (start_state/3 dates and closes it itself).
  # Returns the id of the seeded car, nil without a seed.
  defp insert_seed(nil), do: nil

  defp insert_seed(%{car: car_attrs, states: states}) do
    car =
      case Log.create_car(car_attrs) do
        {:ok, car} ->
          car

        {:error, changeset} ->
          raise ArgumentError, "seed.car rejected: #{inspect(changeset.errors)}"
      end

    for attrs <- states do
      case %State{car_id: car.id} |> State.changeset(attrs) |> Repo.insert() do
        {:ok, _state} ->
          :ok

        {:error, changeset} ->
          raise ArgumentError, "seed.states row rejected: #{inspect(changeset.errors)}"
      end
    end

    car.id
  end

  # A seed only reaches the import through the car of its run: one the
  # import did not take — another vin, vid and eid than the files, or no car
  # at all — would leave its states outside the run and the date_limit
  # unseeded, so the scenario would not show what it seeds.
  defp assert_seeded_car!(nil, _car_id), do: :ok
  defp assert_seeded_car!(seeded, seeded), do: :ok

  defp assert_seeded_car!(_seeded, car_id) do
    raise ArgumentError,
          "the import's run names car #{inspect(car_id)}, not the seeded car — seed.car must " <>
            "match the vehicle of the files by vin, vid or eid (Vehicles.create_or_update/1)"
  end

  ## Replay

  # The import and its vehicle log what they skip and why they fail; the
  # golden pins that outcome, the log is not behaviour. Captured as the
  # machinery tests capture the log of a failing replay (ExUnit.CaptureLog).
  # Returns the car of the import's run (nil without one), the source key of
  # the scenario's directory and the canonical outcome; the database is
  # captured by the harness once every process of the import is down.
  @doc false
  def replay(input) do
    scenario = scenario!(input)
    {result, _log} = ExUnit.CaptureLog.with_log(fn -> replay_import(scenario) end)
    result
  end

  defp replay_import(%{path: path, timezone: timezone, inject: inject, seed: seed}) do
    # The production supervision of the import: one_for_one with OTP's
    # default restart intensity, like TeslaMate.Supervisor. The wrapper
    # itself is temporary: the test supervisor must not retry one that gave
    # up.
    sup_id = {__MODULE__, System.unique_integer([:positive])}

    sup_spec = %{
      id: sup_id,
      start: {Supervisor, :start_link, [[{Import, directory: path}], [strategy: :one_for_one]]},
      type: :supervisor,
      restart: :temporary
    }

    seeded_car_id = insert_seed(seed)
    :ok = inject_fault(inject)
    listener = start_listener()
    {:ok, sup} = start_supervised(sup_spec)
    import_pid = import_child!(sup)
    imports = import_identities(import_pid)

    # Monitored before the run: the import may crash right after it replied,
    # and a monitor set later would only see :noproc instead of the reason.
    ref = Process.monitor(import_pid)
    reply = Import.run(timezone)

    {status, crash, restarted} =
      case reply do
        :ok ->
          settle(sup, import_pid, ref)

        {:error, _reason} ->
          status = Import.get_status()
          assert_up!(ref, status)
          {status, nil, []}
      end

    :ok = stop_supervised(sup_id)
    stop_listener(listener)
    :ok = remove_fault(inject)

    # No process the import started that writes or holds a registered name
    # may outlive the capture: the vehicle writes rows, and a FakeApi left
    # behind would hold its registered name against the next run.
    await_descendants_down(Enum.uniq(imports ++ restarted))

    car_id = import_car_id()
    :ok = assert_seeded_car!(seeded_car_id, car_id)

    %{
      car_id: car_id,
      source_key: Checkpoint.source_key(path),
      outcome:
        %{
          "run" => canonical_reply(reply),
          "status" => canonical_status(status),
          "crash" => canonical_crash(crash)
        }
        |> Jason.encode!()
        |> Jason.decode!()
    }
  end

  # The import broadcasts its status on every change (Import.subscribe/0, the
  # channel the UI listens on). A listener process holds the subscription, so
  # it ends with the replay instead of piling up in the test process across
  # the two record runs.
  defp start_listener do
    collector = self()

    pid =
      spawn_link(fn ->
        :ok = Import.subscribe()
        send(collector, {:import_listener, self(), :subscribed})
        forward_statuses(collector)
      end)

    receive do
      {:import_listener, ^pid, :subscribed} -> pid
    after
      @down_deadline_ms -> flunk("the import status listener never subscribed")
    end
  end

  defp forward_statuses(collector) do
    receive do
      %Status{} = status ->
        send(collector, {:import_status, status})
        forward_statuses(collector)
    end
  end

  defp stop_listener(pid) do
    ref = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, @down_deadline_ms
    flush_statuses()
  end

  defp flush_statuses do
    receive do
      {:import_status, _status} -> flush_statuses()
    after
      0 -> :ok
    end
  end

  defp import_child!(sup) do
    case Supervisor.which_children(sup) do
      [{Import, pid, :worker, _modules}] when is_pid(pid) -> pid
      other -> flunk("the import supervisor holds no running import: #{inspect(other)}")
    end
  end

  # The outcome is event-driven: a broadcast status in a final state, or the
  # import process going down. A crashed import is restarted by its
  # supervisor; the restarted process reads the directory and restores the
  # interrupted run in its init, and nothing starts a run again, so its
  # status is the outcome. Returns the identities of a restarted import.
  defp settle(sup, pid, ref) do
    receive do
      {:import_status, %Status{state: state}} when state in [:complete, :error] ->
        status = Import.get_status()
        assert_up!(ref, status)
        {status, nil, []}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        new_pid = restarted_import(sup, pid)
        restarted = import_identities(new_pid)
        new_ref = Process.monitor(new_pid)
        status = GenStateMachine.call(new_pid, :get_status)
        assert_up!(new_ref, status)

        if status.state == :running do
          flunk("the restarted import is running without a run call")
        end

        {status, {:crash, reason}, restarted}
    after
      @settle_deadline_ms ->
        flunk("the import reached no final status within #{@settle_deadline_ms} ms")
    end
  end

  # A crash after the status was read would escape the capture.
  @doc false
  def assert_up!(ref, %Status{state: state}) do
    unless Process.demonitor(ref, [:flush, :info]) do
      flunk("the import went down after its status #{inspect(state)} was read")
    end
  end

  # The restart is only observable once the supervisor has handled the exit:
  # a bounded read of its child list, as the halt read of the vehicle state
  # machine. A supervisor that gives up has met a crash loop, which takes
  # TeslaMate.Supervisor down in production — outside the replay.
  defp restarted_import(sup, old_pid, attempts \\ 200)

  defp restarted_import(_sup, _old_pid, 0),
    do: flunk("the import supervisor did not restart the crashed import")

  defp restarted_import(sup, old_pid, attempts) do
    case Supervisor.which_children(sup) do
      [{Import, pid, :worker, _modules}] when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        Process.sleep(5)
        restarted_import(sup, old_pid, attempts - 1)
    end
  catch
    :exit, reason ->
      flunk("the import supervisor gave up after a crash loop: #{inspect(reason)}")
  end

  # A process started through proc_lib (GenServer, gen_statem, Agent) records
  # a registered parent among its $ancestors by its name, an unregistered one
  # by its pid: the vehicle and the FakeApi carry the import's registered
  # name, and the vehicle's fetch tasks (Task.async) inherit it. The workers
  # of the import's Task.async_stream carry neither — the stream spawns them
  # from an intermediate process — but they only parse rows: they write
  # nothing and register no name.
  @doc false
  def import_identities(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, []} -> [pid]
      {:registered_name, name} -> [pid, name]
      nil -> flunk("the import went down before its identity was read")
    end
  end

  # Every process an import started that writes or holds a registered name
  # carries it among its ancestors — the vehicle, its fetch tasks, the
  # FakeApi.
  defp await_descendants_down(imports) do
    refs = for pid <- descendants(imports), do: {Process.monitor(pid), pid}

    for {ref, pid} <- refs do
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        @down_deadline_ms ->
          flunk("a process of the import outlived it: #{inspect(Process.info(pid))}")
      end
    end

    :ok
  end

  @doc false
  def descendants(imports), do: Enum.filter(Process.list(), &descendant?(&1, imports))

  defp descendant?(pid, imports) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} ->
        ancestors = Keyword.get(dictionary, :"$ancestors", [])
        Enum.any?(ancestors, &(&1 in imports))

      nil ->
        false
    end
  end

  ## Outcome

  # The car the import created is the car of its run; an import that never
  # got to create one leaves no car.
  defp import_car_id do
    case Repo.query!("SELECT DISTINCT car_id FROM import_runs WHERE car_id IS NOT NULL") do
      %{rows: []} -> nil
      %{rows: [[car_id]]} -> car_id
      %{rows: rows} -> raise "the import runs name more than one car: #{inspect(rows)}"
    end
  end

  defp canonical_reply(:ok), do: "ok"
  defp canonical_reply({:error, reason}), do: %{"error" => canonical_reason(reason)}

  defp canonical_crash(nil), do: nil
  defp canonical_crash({:crash, reason}), do: %{"reason" => canonical_reason(reason)}

  defp canonical_status(%Status{} = status) do
    status
    |> Map.from_struct()
    |> Map.new(fn
      {:message, message} ->
        {:message, canonical_reason(message)}

      {:files, files} ->
        {:files, Enum.map(files, &canonical_file/1)}

      {:rejection_examples, examples} ->
        {:rejection_examples, Enum.map(examples, &Map.from_struct/1)}

      {:date_limit_row, %RejectedRow{} = row} ->
        {:date_limit_row, Map.from_struct(row)}

      other ->
        other
    end)
  end

  # The path is the scenario's directory joined with the file name; the
  # directory is input, the name is what the status reports.
  defp canonical_file(%{path: path} = file) do
    file
    |> Map.delete(:path)
    |> Map.put(:file, Path.basename(path))
  end

  @doc """
  An error reason or exit reason as the golden pins it, a closed set: atoms
  as strings, an exception as its module and message, and an exception that
  carries a stacktrace — the exit reason of a process that raised — with the
  stacktrace omitted: its line numbers move with every edit of the code it
  passes through, which is not behaviour. Any other reason raises: a pid or
  a reference in it would make the golden differ from run to run.
  """
  def canonical_reason(nil), do: nil
  def canonical_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  def canonical_reason(%{__exception__: true} = exception) do
    %{"exception" => inspect(exception.__struct__), "message" => Exception.message(exception)}
  end

  def canonical_reason({%{__exception__: true} = exception, stacktrace})
      when is_list(stacktrace) do
    Map.put(canonical_reason(exception), "stacktrace", "<omitted>")
  end

  def canonical_reason(other) do
    raise ArgumentError,
          "the reason #{inspect(other)} is outside the closed set canonical_reason/1 pins " <>
            "(nil, an atom, an exception, an exception with its stacktrace) — extend it " <>
            "with a canonical form that holds no pid, reference or line number"
  end
end
