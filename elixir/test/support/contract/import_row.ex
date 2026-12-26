defmodule TeslaMate.Contract.ImportRow do
  @moduledoc """
  Reading one row of a CSV import.

  `given`: `row`, the cells by column name, and `timezone`, the local time zone
  of the dates in it. A cell `{"base64": ...}` holds bytes that are no text.

  The result is `{"ok": {"timestamp", ...}}` with the milliseconds since the
  epoch and every value read from the row, by the part of the vehicle it
  belongs to; or `{"error": <reason>, "fields": [...]}` for a row the import
  rejects. `vehicle_id` is the number the car is stored with. A row gets a
  generated `id`, which is left out.
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.Vehicle
  alias TeslaMate.Contract
  alias TeslaMate.Import.{LineParser, RowValidator}

  @impl true
  def run(given) do
    [row, timezone] = Contract.take!(given, ["row", "timezone"])

    row =
      Map.new(row, fn
        {column, %{"base64" => bytes}} -> {column, Base.decode64!(bytes)}
        {column, text} -> {column, text}
      end)

    case RowValidator.parse(row, timezone) do
      {:ok, %Vehicle{} = vehicle} -> %{ok: values(vehicle)}
      {:error, reason, fields} -> %{error: reason, fields: fields}
    end
  end

  defp values(vehicle) do
    for {path, _type} <- LineParser.field_types(),
        path != [:id],
        List.last(path) != :timestamp,
        value <- [get_in(vehicle, Enum.map(path, &Access.key!/1))],
        value not in [nil, ""],
        {:ok, value} =
          if(path == [:vehicle_id], do: Ecto.Type.cast(:id, value), else: {:ok, value}),
        reduce: %{timestamp: vehicle.drive_state.timestamp} do
      values -> put_in(values, Enum.map(path, &Access.key(&1, %{})), value)
    end
  end
end
