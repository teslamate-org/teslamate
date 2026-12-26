defmodule TeslaMate.Contract.OpenSessions do
  @moduledoc """
  Deleting drives and charging processes that were never closed, for the car
  an import continues or a user cleans up.

  `given`: `car`, a label, and `before`, the date the sessions must lie
  before, or null for every open one; or `session`, the label of a single drive
  or charging process, which is deleted if it is still open.

  The result lists the deleted sessions as `[<label>, <rows deleted with it>]`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @tables %{drive: "drives", charging_process: "charging_processes"}

  @impl true
  def run(given) do
    case Contract.take!(given, [], ["car", "before", "session"]) do
      [car, before, nil] when is_binary(car) -> delete_all(car, before)
      [nil, nil, session] when is_binary(session) -> delete(session)
    end
  end

  defp delete_all(car, before) do
    date_limit =
      with date when is_binary(date) <- before do
        {:ok, date, 0} = DateTime.from_iso8601(date)
        date
      end

    {:ok, deleted} =
      car |> Database.id!() |> Log.get_car!() |> Log.delete_open_sessions_before(date_limit)

    Enum.map(deleted, &outcome/1)
  end

  defp delete(session) do
    schema = if session =~ "drives", do: Log.Drive, else: Log.ChargingProcess
    {:ok, deleted} = schema |> struct!(id: Database.id!(session)) |> Log.delete_open_session()
    if deleted, do: [outcome(deleted)], else: []
  end

  defp outcome({kind, id, rows}), do: [Database.label(@tables[kind], id), rows]
end
