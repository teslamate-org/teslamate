defmodule TeslaMate.Import.LineParserTest do
  use ExUnit.Case, async: true

  alias TeslaApi.Vehicle.State.{Charge, Climate, Drive, VehicleConfig, VehicleState}
  alias TeslaMate.Import.LineParser

  test "rounds fractional battery levels from TeslaFi exports" do
    assert %TeslaApi.Vehicle{
             charge_state: %Charge{battery_level: 28, usable_battery_level: 29}
           } =
             LineParser.parse(
               %{"battery_level" => "28.01", "usable_battery_level" => "28.5"},
               "Etc/UTC",
               0
             )

    assert %TeslaApi.Vehicle{
             charge_state: %Charge{battery_level: 29, usable_battery_level: 30}
           } =
             LineParser.parse(
               %{"battery_level" => "29", "usable_battery_level" => "30"},
               "Etc/UTC",
               0
             )
  end

  test "keeps the fields the API delivers as strings as strings" do
    assert %TeslaApi.Vehicle{
             vin: "12345",
             state: "1",
             display_name: "True",
             vehicle_config: %VehicleConfig{
               car_type: "3",
               trim_badging: "85",
               exterior_color: "0",
               wheel_type: "19",
               spoiler_type: "False"
             },
             drive_state: %Drive{shift_state: "1"},
             charge_state: %Charge{
               conn_charge_cable: "2",
               fast_charger_brand: "true",
               fast_charger_type: "1.5",
               charging_state: "0"
             },
             vehicle_state: %VehicleState{car_version: "2019.40"}
           } =
             LineParser.parse(
               %{
                 "vin" => "12345",
                 "state" => "1",
                 "display_name" => "True",
                 "car_type" => "3",
                 "trim_badging" => "85",
                 "exterior_color" => "0",
                 "wheel_type" => "19",
                 "spoiler_type" => "False",
                 "shift_state" => "1",
                 "conn_charge_cable" => "2",
                 "fast_charger_brand" => "true",
                 "fast_charger_type" => "1.5",
                 "charging_state" => "0",
                 "car_version" => "2019.40"
               },
               "Etc/UTC",
               0
             )

    assert %TeslaApi.Vehicle{display_name: "1.5"} =
             LineParser.parse(%{"vehicle_name" => "1.5"}, "Etc/UTC", 0)
  end

  test "keeps the exceptions for empty values, the state and booleans" do
    for empty <- ["", "None", "none"] do
      assert %TeslaApi.Vehicle{
               vin: nil,
               vehicle_config: %VehicleConfig{trim_badging: nil},
               vehicle_state: %VehicleState{car_version: nil}
             } =
               LineParser.parse(
                 %{"vin" => empty, "trim_badging" => empty, "car_version" => empty},
                 "Etc/UTC",
                 0
               )
    end

    for state <- ["waking", "shutdown"] do
      assert %TeslaApi.Vehicle{state: "online"} =
               LineParser.parse(%{"state" => state}, "Etc/UTC", 0)
    end

    assert %TeslaApi.Vehicle{
             charge_state: %Charge{fast_charger_present: true, battery_heater_on: false},
             climate_state: %Climate{is_climate_on: true}
           } =
             LineParser.parse(
               %{
                 "fast_charger_present" => "1",
                 "battery_heater_on" => "False",
                 "is_climate_on" => "TRUE"
               },
               "Etc/UTC",
               0
             )
  end

  test "reads numeric flags of the boolean columns" do
    columns = [
      charge_state: ~w(battery_heater_on fast_charger_present not_enough_power_to_heat),
      climate_state: ~w(battery_heater battery_heater_no_power is_climate_on is_rear_defroster_on
           is_front_defroster_on)
    ]

    for {state, names} <- columns,
        name <- names,
        {flag, value} <- [{"0", false}, {"1", true}, {"3", true}] do
      vehicle = LineParser.parse(%{name => flag}, "Etc/UTC", 0)

      assert vehicle |> Map.fetch!(state) |> Map.fetch!(String.to_existing_atom(name)) ==
               value,
             "#{name} = #{flag}"
    end
  end

  test "requires a prevalidated timestamp" do
    Code.ensure_loaded!(LineParser)
    refute function_exported?(LineParser, :parse, 2)
  end
end
