defmodule TeslaMate.Contract.Efficiency do
  @moduledoc """
  The efficiency of a car, the energy in kWh that a kilometre of range takes, as
  derived from its charges. TeslaMate derives it at the end of every charge, and
  for every car when the user changes the preferred range.

  `given`: `preferred_range`, `rated` or `ideal`, and `charges`, each with the
  columns of a charging process and, with `times`, as often. One belongs to
  `cars_1` unless it names another `car`, takes 60 minutes and ends at 80 percent
  unless it says otherwise.

  The result is the efficiency of `cars_1`, null as long as there is none.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Log.ChargingProcess
  alias TeslaMate.Settings.GlobalSettings

  @impl true
  def run(given) do
    [preferred_range, charges] = Contract.take!(given, ["preferred_range", "charges"])
    for charge <- charges, do: store(charge)

    :ok =
      Log.recalculate_efficiencies(%GlobalSettings{
        preferred_range: String.to_existing_atom(preferred_range)
      })

    Log.get_car!(Database.id!("cars_1")).efficiency
  after
    Repo.delete_all(ChargingProcess)
  end

  defp store(charge) do
    {times, charge} = Map.pop(charge, "times", 1)
    {car, columns} = Map.pop(charge, "car", "cars_1")

    attrs =
      Map.merge(
        %{
          "start_date" => "2024-01-01T10:00:00Z",
          "end_date" => "2024-01-01T11:00:00Z",
          "duration_min" => 60,
          "end_battery_level" => 80
        },
        columns
      )

    for _n <- 1..times do
      {:ok, _charging_process} =
        %ChargingProcess{car_id: Database.id!(car), position_id: Database.id!("positions_1")}
        |> ChargingProcess.changeset(attrs)
        |> Repo.insert()
    end
  end
end
