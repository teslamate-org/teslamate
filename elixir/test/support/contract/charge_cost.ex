defmodule TeslaMate.Contract.ChargeCost do
  @moduledoc """
  The page on which the user enters what a charge has cost.

  `given`: `charging_process`, a label, the `cost` as typed and its `mode`:
  `total`, `per_kwh` or `per_minute`. The result is `"ok"`; what counts is
  the cost the database holds then.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias TeslaMate.Contract
  alias TeslaMate.Contract.Database

  @endpoint TeslaMateWeb.Endpoint

  @impl true
  def run(given) do
    [id, cost, mode] = Contract.take!(given, ["charging_process", "cost", "mode"])
    start_supervised!(@endpoint)

    {:ok, view, _html} = live(build_conn(), "/charge-cost/#{Database.id!(id)}")
    _html = render_submit(view, :save, %{charging_process: %{cost: cost, mode: mode}})

    "ok"
  end
end
