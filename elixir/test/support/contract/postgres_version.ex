defmodule TeslaMate.Contract.PostgresVersion do
  @moduledoc """
  The PostgreSQL versions TeslaMate starts with.

  `given`: `version`, as `SELECT version()` names it, and `number`, the
  server's `server_version_num`. The result is `supported`, `supported with a
  warning` or `{"refused": <message>}`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.CaptureLog, only: [with_log: 2]

  alias TeslaMate.{Contract, DatabaseCheck}

  @impl true
  def run(given) do
    [version, number] = Contract.take!(given, ["version", "number"])

    server = %DatabaseCheck.Version{
      version_string: version,
      version_num: number,
      major: div(number, 100)
    }

    {:ok, log} =
      with_log([level: :warning], fn -> DatabaseCheck.check_compatibility(server) end)

    if log =~ version, do: "supported with a warning", else: "supported"
  rescue
    error in RuntimeError -> %{refused: error.message}
  end
end
