defmodule TeslaMate.Contract.CsvImport do
  @moduledoc """
  The course of a CSV import: starting, resuming and discarding it, and what
  it leaves behind when something fails. What a row becomes is the subject of
  `import_row` and of the characterization scenarios `import_*`.

  `given`: `files`, the files of the import directory by name, each a file
  below `test/fixtures/import`, `{"from": <file>, "lines": <n>}` for its first
  n lines, with `append` after them, `{"text": ...}` or `"directory"` for one that
  cannot be read; null for a directory that does not exist. `steps` run one
  after the other, the first one after TeslaMate has started:

    * `{"run": <time zone>}` — the user starts the import, which runs until it
      is over
    * `{"run": <time zone>, "down_at": <date>}` — TeslaMate goes down before
      the position of that date is stored
    * `{"run": <time zone>, "fails_at": <date>}` — storing the position of that
      date fails, and with it the logger of the import
    * `{"run": <time zone>, "closing_fails": true}` — a drive or charge that is
      open at the end cannot be closed
    * `"start"` — TeslaMate starts again
    * `"discard"` — the user discards the interrupted import
    * `{"add": <files>}` — files are added
    * `"reload"` — the user has the directory read again

  The result lists for each step the `error` it was refused with, if it was,
  and the status after it, without what is empty; then the `runs`, and the
  `drives` and `charging_processes` with the dates and the number of rows
  they consist of. `positions` counts all of them.
  """
  @behaviour TeslaMate.Contract

  import Ecto.Query
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2, stop_supervised!: 1]
  import Mock

  alias TeslaMate.{Contract, Import, Log, Repair, Repo}
  alias TeslaMate.Import.{Run, Status}
  alias TeslaMate.Log.{Charge, ChargingProcess, Drive, Position}

  @fixtures Path.expand("../../fixtures/import", __DIR__)
  @deadline_ms 10_000

  @impl true
  def run(given) do
    [files, steps] = Contract.take!(given, ["files", "steps"])
    directory = Path.join(System.tmp_dir!(), "contract_csv_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(directory) end)
    if files, do: write(directory, files)

    # The lookup of addresses is not part of the import.
    with_mock Repair, trigger_run: fn -> :ok end do
      start(directory)
      steps = Enum.map(steps, &step(&1, directory))
      stop_supervised!(Import)

      %{
        steps: steps,
        runs:
          Repo.all(
            from r in Run, order_by: r.id, select: %{status: r.status, timezone: r.timezone}
          ),
        drives: sessions(Drive, Position, :drive_id),
        charging_processes: sessions(ChargingProcess, Charge, :charging_process_id),
        positions: Repo.aggregate(Position, :count)
      }
    end
  end

  defp step("start", directory) do
    if Process.whereis(Import), do: stop_supervised!(Import)
    start(directory)
    status()
  end

  defp step("discard", _directory), do: outcome(Import.discard_interrupted_run())

  defp step("reload", _directory) do
    :ok = Import.reload_directory()
    status()
  end

  defp step(%{"add" => files}, directory) do
    write(directory, files)
    status()
  end

  defp step(%{"run" => timezone} = step, _directory) do
    case Map.drop(step, ["run"]) |> Map.to_list() do
      [] -> import!(timezone)
      [{"closing_fails", true}] -> import_with_open_drive!(timezone)
      [{"fails_at", date}] -> import_failing_at!(timezone, date)
      [{"down_at", date}] -> import_down_at!(timezone, date)
    end
  end

  defp import!(timezone) do
    :ok = Import.subscribe()

    try do
      with :ok <- Import.run(timezone), do: await_end()
    after
      Phoenix.PubSub.unsubscribe(TeslaMate.PubSub, "#{Import}/state")
      flush()
    end
    |> outcome()
  end

  defp import_with_open_drive!(timezone) do
    with_mock Log, [:passthrough],
      close_drive: fn _drive -> raise Postgrex.Error, message: "no connection" end,
      complete_charging_process: fn _charge -> raise Postgrex.Error, message: "no connection" end do
      import!(timezone)
    end
  end

  defp import_failing_at!(timezone, date) do
    storing(date, fn -> raise "cannot store the position" end, fn -> import!(timezone) end)
  end

  defp import_down_at!(timezone, date) do
    case_process = self()

    block = fn ->
      send(case_process, :reached)
      Process.sleep(:infinity)
    end

    storing(date, block, fn ->
      :ok = Import.run(timezone)

      receive do
        :reached -> stop_supervised!(Import)
      after
        @deadline_ms -> raise "the import does not get to #{date}"
      end
    end)

    "down"
  end

  # Runs `fun` while storing the position of a drive at `date` calls `fault`.
  defp storing(date, fault, fun) do
    {:ok, date, 0} = DateTime.from_iso8601(date <> "Z")

    insert_position = fn
      %Drive{} = drive, %{date: at} = attrs ->
        if DateTime.compare(at, date) == :eq, do: fault.(), else: passthrough([drive, attrs])

      car, attrs ->
        passthrough([car, attrs])
    end

    with_mock Log, [:passthrough], insert_position: insert_position do
      fun.()
    end
  end

  defp await_end do
    receive do
      %Status{state: state} when state in [:complete, :error] -> :ok
      %Status{} -> await_end()
    after
      @deadline_ms -> raise "the import does not end: #{inspect(Import.get_status())}"
    end
  end

  defp flush do
    receive do
      %Status{} -> flush()
    after
      0 -> :ok
    end
  end

  defp outcome(:ok), do: status()
  defp outcome({:error, reason}), do: Map.put(status(), :error, reason)

  defp status do
    %Status{} = status = Import.get_status()

    %{
      state: status.state,
      message: message(status.message),
      imported: for(%{complete: true, path: path} <- status.files, do: Path.basename(path)),
      pending: for(%{complete: false, path: path} <- status.files, do: Path.basename(path)),
      rejected_rows: status.rejected_rows,
      rejected: for(row <- status.rejection_examples, do: "#{row.file}:#{row.row} #{row.reason}"),
      stopped_at: with(%{file: file, row: row} <- status.date_limit_row, do: "#{file}:#{row}"),
      resume_timezone: status.resume_timezone
    }
    |> Map.reject(fn {_key, value} -> value in [nil, [], 0] end)
  end

  defp message(nil), do: nil
  defp message(reason) when is_atom(reason), do: reason
  defp message({%{__exception__: true} = error, _stacktrace}), do: Exception.message(error)
  defp message(%{__exception__: true} = error), do: Exception.message(error)

  defp sessions(session, row, reference) do
    counts =
      Map.new(
        Repo.all(
          from r in row, group_by: field(r, ^reference), select: {field(r, ^reference), count()}
        )
      )

    for s <- Repo.all(from s in session, order_by: s.id) do
      %{start: date(s.start_date), end: date(s.end_date), rows: Map.get(counts, s.id, 0)}
    end
  end

  defp date(nil), do: nil
  defp date(date), do: date |> DateTime.truncate(:second) |> DateTime.to_naive()

  defp start(directory),
    do: start_supervised!({Import, directory: directory}, restart: :temporary)

  defp write(directory, files) do
    File.mkdir_p!(directory)

    for {name, source} <- files do
      path = Path.join(directory, name)
      if source == "directory", do: File.mkdir!(path), else: File.write!(path, content(source))
    end
  end

  defp content(%{"from" => file, "lines" => lines} = source) do
    rows = file |> content() |> String.split("\n") |> Enum.take(lines)
    Enum.map_join(rows, &(&1 <> "\n")) <> Map.get(source, "append", "")
  end

  defp content(%{"text" => text}), do: text
  defp content(file), do: @fixtures |> Path.join(file) |> File.read!()
end
