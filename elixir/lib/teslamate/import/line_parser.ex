defmodule TeslaMate.Import.LineParser do
  use Timex

  require Logger

  alias TeslaApi.Vehicle.State.{Charge, Climate, Drive, VehicleConfig, VehicleState}
  alias TeslaApi.Vehicle

  # The API type of each field the import uses: RowValidator checks the parsed
  # values against it, and map_value/2 keeps the fields the API delivers as
  # strings as strings. Their CSV column is named after the last path element.
  @field_types [
    {[:id], :integer},
    {[:vehicle_id], :castable_integer},
    {[:vin], :string},
    {[:state], :string},
    {[:display_name], :string},
    {[:vehicle_config, :car_type], :string},
    {[:vehicle_config, :trim_badging], :string},
    {[:vehicle_config, :exterior_color], :string},
    {[:vehicle_config, :wheel_type], :string},
    {[:vehicle_config, :spoiler_type], :string},
    {[:drive_state, :timestamp], :integer},
    {[:drive_state, :latitude], :number},
    {[:drive_state, :longitude], :number},
    {[:drive_state, :speed], :number},
    {[:drive_state, :power], :integer},
    {[:drive_state, :shift_state], :string},
    {[:charge_state, :timestamp], :integer},
    {[:charge_state, :battery_level], :integer},
    {[:charge_state, :usable_battery_level], :integer},
    {[:charge_state, :battery_range], :number},
    {[:charge_state, :ideal_battery_range], :number},
    {[:charge_state, :est_battery_range], :number},
    {[:charge_state, :charge_energy_added], :number},
    {[:charge_state, :charger_actual_current], :integer},
    {[:charge_state, :charger_phases], :integer},
    {[:charge_state, :charger_pilot_current], :integer},
    {[:charge_state, :charger_power], :integer},
    {[:charge_state, :charger_voltage], :integer},
    {[:charge_state, :conn_charge_cable], :string},
    {[:charge_state, :fast_charger_brand], :string},
    {[:charge_state, :fast_charger_type], :string},
    {[:charge_state, :charging_state], :string},
    {[:charge_state, :battery_heater_on], :boolean},
    {[:charge_state, :fast_charger_present], :boolean},
    {[:charge_state, :not_enough_power_to_heat], :boolean},
    {[:climate_state, :timestamp], :integer},
    {[:climate_state, :outside_temp], :number},
    {[:climate_state, :inside_temp], :number},
    {[:climate_state, :fan_status], :integer},
    {[:climate_state, :driver_temp_setting], :number},
    {[:climate_state, :passenger_temp_setting], :number},
    {[:climate_state, :battery_heater], :boolean},
    {[:climate_state, :battery_heater_no_power], :boolean},
    {[:climate_state, :is_climate_on], :boolean},
    {[:climate_state, :is_rear_defroster_on], :boolean},
    {[:climate_state, :is_front_defroster_on], :boolean},
    {[:vehicle_state, :timestamp], :integer},
    {[:vehicle_state, :odometer], :number},
    {[:vehicle_state, :car_version], :string},
    {[:vehicle_state, :tpms_pressure_fl], :number},
    {[:vehicle_state, :tpms_pressure_fr], :number},
    {[:vehicle_state, :tpms_pressure_rl], :number},
    {[:vehicle_state, :tpms_pressure_rr], :number}
  ]

  def field_types, do: @field_types

  @string_columns for {path, :string} <- @field_types, do: path |> List.last() |> to_string()
  @boolean_columns for {path, :boolean} <- @field_types, do: path |> List.last() |> to_string()

  @default_vehicle %{
    "display_name" => "",
    "charge_state" => %{},
    "climate_state" => %{},
    "drive_state" => %{},
    "vehicle_config" => %{},
    "vehicle_state" => %{}
  }

  def parse(line, _tz, timestamp) when is_map(line) and is_integer(timestamp) do
    line
    |> Enum.reduce(@default_vehicle, &into_vehicle(&1, &2, timestamp))
    |> Vehicle.result()
  end

  def parse_timestamp(value, tz) when is_binary(value) do
    with {:ok, datetime} <- parse_datetime(value) do
      case DateTime.from_naive(datetime, tz) do
        {:ok, datetime} ->
          {:ok, DateTime.to_unix(datetime, :millisecond)}

        {:ambiguous, _first_dt, _second_dt} ->
          {:error, :ambiguous_local_time}

        {:gap, _first_dt, _second_dt} ->
          {:error, :nonexistent_local_time}

        {:error, _reason} ->
          {:error, :invalid_timezone}
      end
    end
  end

  def parse_timestamp(_value, _tz), do: {:error, :invalid_date}

  @charge_state %Charge{} |> Map.keys() |> Enum.map(&to_string/1)
  @climate_state %Climate{} |> Map.keys() |> Enum.map(&to_string/1)
  @drive_state %Drive{} |> Map.keys() |> Enum.map(&to_string/1)
  @vehicle %Vehicle{} |> Map.keys() |> Enum.map(&to_string/1)
  @vehicle_config %VehicleConfig{} |> Map.keys() |> Enum.map(&to_string/1)
  @vehicle_state %VehicleState{} |> Map.keys() |> Enum.map(&to_string/1)

  defp map_value(_, ""), do: nil
  defp map_value(_, "None"), do: nil
  defp map_value(_, "none"), do: nil

  defp map_value("state", "waking"), do: "online"
  defp map_value("state", "shutdown"), do: "online"

  # The API delivers these as strings, whatever they look like: a trim badging
  # of "85" or a car_version of "2019.40" is not a number. vehicle_name is the
  # API's source of display_name.
  defp map_value(key, val) when key in @string_columns, do: val
  defp map_value("vehicle_name", name), do: name

  defp map_value(_, "TRUE"), do: true
  defp map_value(_, "True"), do: true
  defp map_value(_, "true"), do: true
  defp map_value(_, "FALSE"), do: false
  defp map_value(_, "False"), do: false
  defp map_value(_, "false"), do: false

  defp map_value(key, val) when key in ["battery_level", "usable_battery_level"] do
    case map_value(nil, val) do
      number when is_float(number) -> round(number)
      value -> value
    end
  end

  defp map_value("scheduled_charging_start_time", _val), do: nil

  defp map_value(key, val) when key in @boolean_columns do
    case Integer.parse(val) do
      {0, ""} -> false
      {_nonzero, ""} -> true
      _ -> map_value(nil, val)
    end
  end

  defp map_value(_key, val) do
    case Integer.parse(val) do
      {i, ""} -> i
      {_, _} -> to_float(val)
      :error -> val
    end
  end

  defp to_float(val) do
    case Float.parse(val) do
      {f, ""} -> f
      {_, _} -> val
      :error -> val
    end
  end

  defp into_vehicle({key, val}, acc, timestamp) do
    case {key, val} do
      {"id", _val} ->
        Map.put(acc, "id", :rand.uniform(65536))

      {"vehicle_id", ""} ->
        Map.put(acc, "vehicle_id", System.get_env("TESLAFI_IMPORT_VEHICLE_ID", "1"))

      {"Date", _val} ->
        ["vehicle_config", "vehicle_state", "drive_state", "climate_state", "charge_state"]
        |> Enum.reduce(acc, fn key, acc -> put_in(acc, [key, "timestamp"], timestamp) end)

      {key, val} when key in @charge_state ->
        put_in(acc, ["charge_state", key], map_value(key, val))

      {key, val} when key in @climate_state ->
        put_in(acc, ["climate_state", key], map_value(key, val))

      {key, val} when key in @drive_state ->
        put_in(acc, ["drive_state", key], map_value(key, val))

      {key, val} when key in @vehicle_config ->
        put_in(acc, ["vehicle_config", key], map_value(key, val))

      {key, val} when key in @vehicle_state ->
        put_in(acc, ["vehicle_state", key], map_value(key, val))

      {key, val} when key in @vehicle ->
        Map.put(acc, key, map_value(key, val))

      {key, _val} ->
        Logger.debug("Unhandled import column: #{inspect(key)}")
        acc
    end
  end

  defp parse_datetime(value) do
    with {:error, _reason} <- Timex.parse(value, "{YYYY}-{M}-{D} {h24}:{m}:{s}"),
         {:error, _reason} <- Timex.parse(value, "{M}/{D}/{YYYY} {h12}:{m}:{s} {AM}"),
         {:error, _reason} <- Timex.parse(value, "{M}/{D}/{YYYY} {h24}:{m}") do
      {:error, :invalid_date}
    end
  end
end
