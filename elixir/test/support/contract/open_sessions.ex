defmodule TeslaMate.Contract.OpenSessions do
  @moduledoc """
  Deleting drives and charging processes that were never closed, for the car
  an import continues or a user cleans up.

  `given`: `car`, a label, and `before`, the date the sessions must lie
  before, or null for every open one.

  The result lists the deleted sessions as `[<label>, <rows deleted with it>]`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @tables %{drive: "drives", charging_process: "charging_processes"}

  @impl true
  def run(given) do
    [car, before] = Contract.take!(given, ["car", "before"])

    date_limit =
      with date when is_binary(date) <- before do
        {:ok, date, 0} = DateTime.from_iso8601(date)
        date
      end

    {:ok, deleted} =
      car |> Database.id!() |> Log.get_car!() |> Log.delete_open_sessions_before(date_limit)

    for {kind, id, rows} <- deleted, do: [Database.label(@tables[kind], id), rows]
  end
end
