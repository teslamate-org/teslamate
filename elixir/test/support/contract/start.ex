defmodule TeslaMate.Contract.Start do
  @moduledoc """
  The start of TeslaMate as a whole, as in the Docker image: it waits for the
  database, migrates it and starts. It runs next to this one, in an operating
  system process and on a database of its own, which is empty at first.

  `given`: `mqtt`, whether a broker is configured, `importing`, whether there
  are files to import, and `postgres`, the `version` and the `number` the server
  names if not its own, as in the contract `postgres_version`.

  The result says whether the database has the tables and columns it has to have
  (`migrated`), also if TeslaMate starts again (`migrated_again`), what is
  `running` then, and the status of the health check over HTTP. If TeslaMate does
  not start, it has the reason instead (`refused`).

  In the log, what differs from machine to machine is named: `$runtime`,
  `$teslamate_version` and `$postgres_version`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ecto.Adapters.Postgres
  alias TeslaMate.{Contract, LogMessages, Release, Repo}

  # What the user or another system notices. The rest is its foundation.
  @services %{
    TeslaMate.Api => "session with Tesla",
    TeslaMate.Import => "import",
    TeslaMate.Mqtt => "mqtt",
    TeslaMate.Repair => "address repair",
    TeslaMate.Terrain => "terrain lookup",
    TeslaMate.Terrain.Repair => "elevation repair",
    TeslaMate.Updater => "update check",
    TeslaMate.Vehicles => "vehicles",
    TeslaMateWeb.Endpoint => "web interface"
  }

  @columns """
  SELECT table_schema || '.' || table_name || '.' || column_name || ' ' || data_type
  FROM information_schema.columns
  WHERE table_schema IN ('public', 'private')
  ORDER BY 1
  """

  @impl true
  def run(given) do
    [mqtt?, importing?, postgres] = Contract.take!(given, ["mqtt", "importing"], ["postgres"])
    config = config(mqtt?, importing?)
    database = config[:teslamate][Repo]
    :ok = Postgres.storage_up(database)
    on_exit(fn -> :ok = Postgres.storage_down(database) end)

    {:ok, other, _node} =
      :peer.start(%{
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    try do
      {started, logs} = :peer.call(other, __MODULE__, :start, [config, postgres], 60_000)
      LogMessages.add(logs)
      columns = Repo.query!(@columns).rows

      Map.merge(started.outcome, %{
        migrated: started.columns == columns,
        migrated_again: started.columns_again == columns
      })
    after
      :peer.stop(other)
    end
  end

  @impl true
  def logged(message) do
    message
    |> String.replace(~r/(System Info: ).+/, "\\1$runtime")
    |> String.replace(~r/(Version: ).+/, "\\1$teslamate_version")
    |> String.replace(~r/(PostgreSQL version )\S+( is compatible) .+/, "\\1$postgres_version\\2")
  end

  # The configuration of this TeslaMate, but for a real one: a database of its
  # own without the sandbox of the tests, and a web interface that listens.
  defp config(mqtt?, importing?) do
    for {app, _description, _version} <- Application.loaded_applications() do
      {app, Application.get_all_env(app)}
    end
    |> Keyword.update!(:teslamate, fn env ->
      env
      |> Keyword.update!(Repo, fn repo ->
        repo
        |> Keyword.drop([:pool, :url])
        |> Keyword.put(:database, Path.basename(Contract.directory()))
      end)
      |> Keyword.update!(TeslaMateWeb.Endpoint, fn endpoint ->
        Keyword.merge(endpoint, server: true, http: [ip: {127, 0, 0, 1}, port: 0])
      end)
      |> Keyword.put(:mqtt, if(mqtt?, do: [host: "127.0.0.1", port: 1]))
      |> Keyword.put(:import_directory, if(importing?, do: import_directory()))
    end)
  end

  defp import_directory do
    directory = Contract.directory()
    File.mkdir_p!(directory)
    File.write!(Path.join(directory, "012018.csv"), "Date\n")
    directory
  end

  @doc "Runs in the other TeslaMate."
  def start(config, postgres) do
    {:ok, _apps} = Application.ensure_all_started(:logger)
    # The console is that of the tests.
    :ok = :logger.remove_handler(:default)
    :ok = Application.load(:teslamate)
    Application.put_all_env(config, persistent: true)

    LogMessages.capture(fn _capture ->
      columns = migrate()
      columns_again = migrate()
      if postgres, do: pretend(postgres)

      outcome =
        case Application.ensure_all_started(:teslamate) do
          {:ok, _apps} -> %{running: running(), health_check: health_check()}
          {:error, reason} -> %{refused: refusal(reason)}
        end

      %{columns: columns, columns_again: columns_again, outcome: outcome}
    end)
  end

  # From now on, this database answers as a server of the given version does:
  # functions that come before those of PostgreSQL.
  defp pretend(%{"version" => version, "number" => number}) do
    statements = [
      "CREATE SCHEMA pretended",
      "CREATE FUNCTION pretended.version() RETURNS text LANGUAGE sql AS " <>
        "$$SELECT 'PostgreSQL #{version} (Debian #{version}-1.pgdg13+1) on x86_64-pc-linux-gnu'$$",
      "CREATE FUNCTION pretended.current_setting(text) RETURNS text LANGUAGE sql AS " <>
        "$$SELECT CASE $1 WHEN 'server_version_num' THEN '#{number}' END$$",
      "DO $$BEGIN EXECUTE format('ALTER DATABASE %I SET search_path = " <>
        "pretended, pg_catalog, public', current_database()); END$$"
    ]

    {:ok, _results, _apps} =
      Ecto.Migrator.with_repo(Repo, &Enum.map(statements, fn sql -> &1.query!(sql) end))
  end

  defp refusal({:teslamate, {:bad_return, {_start, {:EXIT, {%RuntimeError{} = error, _stack}}}}}),
    do: error.message

  defp migrate do
    Release.wait_for_database_and_migrate()
    {:ok, columns, _apps} = Ecto.Migrator.with_repo(Repo, & &1.query!(@columns).rows)
    columns
  end

  defp running do
    for {service, pid, _type, _modules} <- Supervisor.which_children(TeslaMate.Supervisor),
        name = @services[service],
        # Without elevations during an import, see TeslaMate.Terrain.
        not match?({:disabled, _data}, service == TeslaMate.Terrain and :sys.get_state(pid)) do
      name
    end
    |> Enum.sort()
  end

  defp health_check do
    {:ok, {_ip, port}} = TeslaMateWeb.Endpoint.server_info(:http)
    {:ok, _apps} = Application.ensure_all_started(:inets)

    {:ok, {{_version, status, _reason}, _headers, _body}} =
      :httpc.request(~c"http://127.0.0.1:#{port}/health_check")

    status
  end
end
