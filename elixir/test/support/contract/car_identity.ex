defmodule TeslaMate.Contract.CarIdentity do
  @moduledoc """
  The model of a car and the name of its variant, which Tesla does not send but
  TeslaMate derives. The characterization scenarios `identity_*` have it stored.

  `given`: `car_type` and `trim_badging` as Tesla sends them, and `vins`. The
  result has the model and the name of the variant for each VIN.
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.Vehicle.State.VehicleConfig
  alias TeslaMate.Contract
  alias TeslaMate.Vehicles.Vehicle

  @impl true
  def run(given) do
    [car_type, trim_badging, vins] =
      Contract.take!(given, ["car_type", "trim_badging", "vins"])

    config = %VehicleConfig{car_type: car_type, trim_badging: trim_badging}

    Map.new(vins, fn vin ->
      {:ok, %{model: model, marketing_name: name}} =
        Vehicle.identify(%TeslaApi.Vehicle{vin: vin, vehicle_config: config})

      {vin, %{model: model, marketing_name: name}}
    end)
  end
end
