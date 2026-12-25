defmodule TeslaMate.Contract.Configuration do
  @moduledoc """
  The settings TeslaMate reads from the environment when it starts
  (`config/runtime.exs`), as in production.

  `given`: `env` and `read`, the part of the settings the case is about:

    * `database` — the connection to PostgreSQL
    * `http` — where the web interface listens and under which address it is
      reached
    * `mqtt` — the broker and what is published; null if MQTT is disabled
    * `other` — the settings that belong to none of them

  `import_files` lists the files of a directory, whose path takes the place of
  `$import_dir` in `env` and in the result.

  The result is that part, or `{"error": ...}` if TeslaMate does not start:
  its message, or `{"missing": <variable>}`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.CaptureIO, only: [with_io: 1]
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias TeslaMate.Contract

  @runtime_config Path.expand("../../../config/runtime.exs", __DIR__)

  @impl true
  def run(given) do
    [part, import_files] = Contract.take!(given, ["read"], ["import_files"])
    directory = if import_files, do: import_directory(import_files)

    case read(directory) do
      {:ok, config} -> part |> settings(config) |> mask(directory)
      {:error, error} -> %{error: error}
    end
  end

  # The file prints what it finds in the import directory, and compiles its
  # helper module again with every read.
  defp read(directory) do
    if directory, do: System.put_env("IMPORT_DIR", directory)
    options = Code.compiler_options(ignore_module_conflict: true)

    try do
      {config, _output} = with_io(fn -> Config.Reader.read!(@runtime_config, env: :prod) end)
      {:ok, config}
    rescue
      error in System.EnvError -> {:error, %{missing: error.env}}
      error in RuntimeError -> {:error, error.message}
      error in ArgumentError -> {:error, Exception.message(error)}
    after
      Code.compiler_options(options)
      if directory, do: System.delete_env("IMPORT_DIR")
    end
  end

  defp settings("database", config) do
    repo = config[:teslamate][TeslaMate.Repo]
    ssl = if repo[:ssl], do: repo[:ssl_opts]

    %{
      host: repo[:hostname],
      socket_directory: repo[:socket_dir],
      port: String.to_integer(repo[:port]),
      user: repo[:username],
      password: repo[:password],
      name: repo[:database],
      connections: repo[:pool_size],
      timeout_ms: repo[:timeout],
      ipv6: repo[:socket_options] == [:inet6],
      tls:
        if ssl do
          %{
            verify: ssl[:verify] == :verify_peer,
            ca_file: ssl[:cacertfile],
            server_name: ssl[:server_name_indication] && to_string(ssl[:server_name_indication])
          }
        end
    }
  end

  defp settings("http", config) do
    endpoint = config[:teslamate][TeslaMateWeb.Endpoint]
    http = endpoint[:http]

    %{
      listen: listen(http[:ip], http[:transport_options]),
      port: port(http[:port]),
      url_host: endpoint[:url][:host],
      url_path: endpoint[:url][:path],
      check_origin: endpoint[:check_origin],
      longest_header_bytes: http[:protocol_options][:max_header_value_length]
    }
  end

  defp settings("mqtt", config) do
    with [_ | _] = mqtt <- config[:teslamate][:mqtt], do: Map.new(mqtt)
  end

  defp settings("other", config) do
    teslamate = config[:teslamate]

    %{
      default_geofence: teslamate[:default_geofence],
      import_directory: teslamate[:import_directory],
      terrain_cache: teslamate[:srtm_cache],
      encryption_key: teslamate[TeslaMate.Vault][:key],
      time_zone_data: config[:tzdata][:data_dir]
    }
  end

  defp listen({:local, path}, _options), do: %{socket: path}
  defp listen(nil, socket_opts: [:inet6]), do: "every address, IPv4 and IPv6"
  defp listen(ip, _options), do: ip |> :inet.ntoa() |> to_string()

  defp port(port) when is_binary(port), do: String.to_integer(port)
  defp port(port), do: port

  defp import_directory(files) do
    directory =
      Path.join(System.tmp_dir!(), "contract_import_#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)
    for file <- files, do: File.write!(Path.join(directory, file), "")
    directory
  end

  defp mask(settings, nil), do: settings

  defp mask(settings, directory) do
    Map.new(settings, fn
      {key, ^directory} -> {key, "$import_dir"}
      other -> other
    end)
  end
end
