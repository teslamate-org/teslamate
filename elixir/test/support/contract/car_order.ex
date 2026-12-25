defmodule TeslaMate.Contract.CarOrder do
  @moduledoc """
  The order in which the user has the cars displayed.

  `given`: `move`, the label of a car, and `direction`, `up` or `down`. The
  result is the new order.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @directions %{"up" => :up, "down" => :down}

  @impl true
  def run(given) do
    [car, direction] = Contract.take!(given, ["move", "direction"])

    case Log.move_car(Database.id!(car), Map.fetch!(@directions, direction)) do
      {:ok, ids} -> Enum.map(ids, &Database.label("cars", &1))
      {:error, reason} -> %{error: reason}
    end
  end
end
