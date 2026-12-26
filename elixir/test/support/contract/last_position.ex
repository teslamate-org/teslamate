defmodule TeslaMate.Contract.LastPosition do
  @moduledoc """
  The last known position of a car, whose values are shown after a restart until
  the car reports new ones.

  `given`: `car`, a label. The result is the label of the position, null if there
  is none.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @impl true
  def run(given) do
    [car] = Contract.take!(given, ["car"])
    position = car |> Database.id!() |> Log.get_car!() |> Log.get_latest_position()
    if position, do: Database.label("positions", position.id)
  end
end
