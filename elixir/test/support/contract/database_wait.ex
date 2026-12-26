defmodule TeslaMate.Contract.DatabaseWait do
  @moduledoc """
  Waiting for PostgreSQL before the migrations run, as in the Docker image.

  `given`: `attempts`, what the server says to one attempt after the other:
  `answers`, `unreachable` (no connection) or `{"error": <severity>, "code":
  <SQLSTATE>}`. The result is the number of attempts, how long TeslaMate waits
  between them (`waits_ms`) and the error that ends the waiting.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import Mock

  alias TeslaMate.{Contract, Release}

  defmodule Server do
    @moduledoc "Answers the attempts in place of the repo."
    use Agent

    def start_link(attempts), do: Agent.start_link(fn -> {attempts, 0} end, name: __MODULE__)

    def query("SELECT 1", [], _opts) do
      __MODULE__
      |> Agent.get_and_update(fn {[attempt | left], n} -> {attempt, {left, n + 1}} end)
      |> answer()
    end

    def attempts, do: Agent.get(__MODULE__, fn {_left, n} -> n end)

    defp answer("answers"), do: {:ok, %Postgrex.Result{}}
    defp answer("unreachable"), do: {:error, %DBConnection.ConnectionError{message: "refused"}}

    defp answer(%{"error" => severity, "code" => code}) do
      {:error, Postgrex.Error.exception(postgres: %{severity: severity, code: code, message: ""})}
    end
  end

  @impl true
  def run(given) do
    [attempts] = Contract.take!(given, ["attempts"])
    start_supervised!({Server, attempts})

    test = self()

    sleep = fn ms ->
      send(test, {:waits, ms})
      :ok
    end

    result =
      with_mock Process, [:passthrough], sleep: sleep do
        try do
          :ok = Release.wait_for_database(Server)
          %{}
        rescue
          error in Postgrex.Error -> %{error: error.postgres.severity}
        end
      end

    result = Map.put(result, :attempts, Server.attempts())
    waits = waits()
    if waits == [], do: result, else: Map.put(result, :waits_ms, waits)
  end

  defp waits do
    receive do
      {:waits, ms} -> [ms | waits()]
    after
      0 -> []
    end
  end
end
