defmodule TeslaMate.Contract.CarOrder do
  @moduledoc """
  The order in which the user has the cars displayed.

  `given`: nothing, or `move`, the label of a car, and `direction`, `up` or
  `down`. The result is the order, after the move if there is one.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @directions %{"up" => :up, "down" => :down}

  @impl true
  def run(given) do
    case Contract.take!(given, [], ["move", "direction"]) do
      [nil, nil] -> order(Log.list_car_ids_by_display_order())
      [car, direction] -> move(Database.id!(car), Map.fetch!(@directions, direction))
    end
  end

  defp move(car_id, direction) do
    case Log.move_car(car_id, direction) do
      {:ok, ids} -> order(ids)
      {:error, reason} -> %{error: reason}
    end
  end

  defp order(ids), do: Enum.map(ids, &Database.label("cars", &1))
end
