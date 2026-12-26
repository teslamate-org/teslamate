defmodule TeslaMate.Contract.ShownValues do
  @moduledoc """
  What TeslaMate shows and publishes for a value of Tesla's answer, where it is not
  the value itself. When which answer or frame counts is the subject of the
  characterization scenarios `summary_*`.

  `given`: `vehicle`, a part of Tesla's answer, and `values`, the names of the
  shown values the case is about. The result has them, null if they are not known.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.Contract
  alias TeslaMate.Vehicles.Vehicle.Summary

  @impl true
  def run(given) do
    [vehicle, values] = Contract.take!(given, ["vehicle", "values"])

    summary =
      vehicle
      |> TeslaApi.Vehicle.result()
      |> Summary.into(%{
        state: :online,
        since: nil,
        healthy?: true,
        car: nil,
        shown: %{},
        polled?: true,
        driving_status: nil
      })

    Map.new(values, &{&1, Map.fetch!(summary, String.to_existing_atom(&1))})
  end
end
