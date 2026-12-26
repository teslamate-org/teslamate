defmodule TeslaMate.Contract.HttpTimeouts do
  @moduledoc """
  How long TeslaMate waits for a server.

  `given`: `for` is one of

    * `requests` — asks each server once. The result lists for each one how
      long a request waits for a free connection (`connection_ms`) and for the
      answer (`answer_ms`); null: as long as the HTTP client sees fit.
    * `vehicle_list` — loads the vehicles of the account, with the data of the
      one that is online. The result is how long the list waits for that data
      (`list_ms`), what happens then (`on_timeout`: `exit`, the caller goes
      down, or `kill_task`, only the request does) and how long the request
      itself waits (`answer_ms`).
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Api, Auth, Contract, Updater}
  alias TeslaMate.Contract.Http
  alias TeslaMate.Locations.Geocoder

  @name __MODULE__
  @updater Module.concat(__MODULE__, Updater)

  @impl true
  def run(given) do
    [subject] = Contract.take!(given, ["for"])

    start_supervised!(TeslaMate.Vault)
    :ok = Auth.save(%{token: "access-1", refresh_token: "refresh-1"})
    # Renews the tokens, which asks the server for them.
    start_supervised!({Api, name: @name})

    waits(subject)
  end

  defp waits("requests") do
    {:ok, [_vehicle]} = Api.list_vehicles(@name)
    {:ok, _address} = Geocoder.reverse_lookup(52.5, 13.4)
    # Checks for an update before it answers.
    @updater |> tap(&start_supervised!({Updater, name: &1, check_after: 0})) |> :sys.get_state()
    Http.waits()
  end

  defp waits("vehicle_list") do
    opts = options_of_the_list()
    %{answer_ms: answer_ms} = Map.fetch!(Http.waits(), "https://owner-api.teslamotors.com")
    %{list_ms: opts[:timeout], on_timeout: opts[:on_timeout] || :exit, answer_ms: answer_ms}
  end

  # The limit is an option of `Task.async_stream/3`. So the call is watched;
  # to run into the limit would take as long as the limit.
  defp options_of_the_list do
    session = :trace.session_create(@name, self(), [])

    try do
      1 = :trace.function(session, {Task, :async_stream, 3}, true, [])

      # A process cannot watch itself.
      caller = Task.async(fn -> receive do: (:go -> Api.list_vehicles(@name)) end)
      1 = :trace.process(session, caller.pid, true, [:call])
      send(caller.pid, :go)
      {:ok, [_vehicle]} = Task.await(caller)

      receive do
        {:trace, _caller, :call, {Task, :async_stream, [_vehicles, _fun, opts]}} -> opts
      after
        1_000 -> raise "the vehicle list does not use Task.async_stream/3 any more"
      end
    after
      :trace.session_destroy(session)
    end
  end
end
