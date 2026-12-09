defmodule TeslaMate.Import.RowValidator do
  @moduledoc false

  alias TeslaMate.Import.LineParser
  alias TeslaMate.Convert

  @field_types LineParser.field_types()

  @smallint -32_768..32_767
  @integer -2_147_483_648..2_147_483_647
  @bigint -9_223_372_036_854_775_808..9_223_372_036_854_775_807
  @numeric_4_1 {:numeric, 4, 1}
  @numeric_6_2 {:numeric, 6, 2}
  @numeric_8_2 {:numeric, 8, 2}
  @numeric_8_6 {:numeric, 8, 6}
  @numeric_9_6 {:numeric, 9, 6}
  @varchar_255 {:varchar, 255}
  @text :text

  # The column limit of each field the import stores, and how the value is
  # converted before it is stored. A value beyond the limit fails the insert:
  # Postgrex raises for an integer column, PostgreSQL for a numeric(p,s) or
  # varchar(n) one and for a text or varchar(n) value that is not valid UTF-8
  # or holds a NUL byte.
  # smallint: positions.speed (km/h), positions.power, positions/charges
  #   battery_level and usable_battery_level, charges.charger_*
  # integer: positions.fan_status
  # numeric(4,1): positions/charges outside_temp, positions inside_temp,
  #   driver_temp_setting, passenger_temp_setting and tpms_pressure_*
  # numeric(6,2): positions/charges ideal_battery_range_km and
  #   rated_battery_range_km, positions est_battery_range_km (km)
  # numeric(8,2): charges.charge_energy_added
  # numeric(8,6), numeric(9,6): positions.latitude, positions.longitude
  # bigint: cars.vid, which the import writes when it creates the car. Ecto
  #   casts the vehicle_id, as the TESLAFI_IMPORT_VEHICLE_ID fallback is a
  #   string. The CSV id is replaced by a random number and never stored.
  # varchar(255): charges.conn_charge_cable, fast_charger_brand and
  #   fast_charger_type, updates.version (car_version)
  # text: cars.vin and cars.name (display_name), which the import also writes
  #   when it creates the car, cars.trim_badging (upper case), exterior_color,
  #   wheel_type and spoiler_type
  @stored_ranges %{
    [:vehicle_id] => {@bigint, {:cast, :integer}},
    [:vin] => {@text, :as_is},
    [:display_name] => {@text, :as_is},
    [:vehicle_config, :trim_badging] => {@text, {String, :upcase, []}},
    [:vehicle_config, :exterior_color] => {@text, :as_is},
    [:vehicle_config, :wheel_type] => {@text, :as_is},
    [:vehicle_config, :spoiler_type] => {@text, :as_is},
    [:drive_state, :speed] => {@smallint, {Convert, :mph_to_kmh, []}},
    [:drive_state, :power] => {@smallint, :as_is},
    [:drive_state, :latitude] => {@numeric_8_6, :as_is},
    [:drive_state, :longitude] => {@numeric_9_6, :as_is},
    [:charge_state, :battery_level] => {@smallint, :as_is},
    [:charge_state, :usable_battery_level] => {@smallint, :as_is},
    [:charge_state, :battery_range] => {@numeric_6_2, {Convert, :miles_to_km, [2]}},
    [:charge_state, :ideal_battery_range] => {@numeric_6_2, {Convert, :miles_to_km, [2]}},
    [:charge_state, :est_battery_range] => {@numeric_6_2, {Convert, :miles_to_km, [2]}},
    [:charge_state, :charge_energy_added] => {@numeric_8_2, :as_is},
    [:charge_state, :charger_actual_current] => {@smallint, :as_is},
    [:charge_state, :charger_phases] => {@smallint, :as_is},
    [:charge_state, :charger_pilot_current] => {@smallint, :as_is},
    [:charge_state, :charger_power] => {@smallint, :as_is},
    [:charge_state, :charger_voltage] => {@smallint, :as_is},
    [:charge_state, :conn_charge_cable] => {@varchar_255, :as_is},
    [:charge_state, :fast_charger_brand] => {@varchar_255, :as_is},
    [:charge_state, :fast_charger_type] => {@varchar_255, :as_is},
    [:climate_state, :outside_temp] => {@numeric_4_1, :as_is},
    [:climate_state, :inside_temp] => {@numeric_4_1, :as_is},
    [:climate_state, :fan_status] => {@integer, :as_is},
    [:climate_state, :driver_temp_setting] => {@numeric_4_1, :as_is},
    [:climate_state, :passenger_temp_setting] => {@numeric_4_1, :as_is},
    [:vehicle_state, :tpms_pressure_fl] => {@numeric_4_1, :as_is},
    [:vehicle_state, :tpms_pressure_fr] => {@numeric_4_1, :as_is},
    [:vehicle_state, :tpms_pressure_rl] => {@numeric_4_1, :as_is},
    [:vehicle_state, :tpms_pressure_rr] => {@numeric_4_1, :as_is},
    [:vehicle_state, :car_version] => {@varchar_255, :as_is}
  }

  def parse(row, timezone) when is_map(row) do
    with {:ok, timestamp} <- LineParser.parse_timestamp(Map.get(row, "Date"), timezone) do
      vehicle = LineParser.parse(row, timezone, timestamp)

      case invalid_fields(vehicle) do
        [] -> {:ok, vehicle}
        fields -> {:error, :invalid_fields, fields}
      end
    else
      {:error, reason} -> {:error, reason, ["Date"]}
    end
  rescue
    _error in [
      ArgumentError,
      ArithmeticError,
      BadMapError,
      FunctionClauseError,
      KeyError,
      MatchError
    ] ->
      {:error, :parse_error, []}
  end

  defp invalid_fields(vehicle) do
    @field_types
    |> Enum.reject(fn {path, type} ->
      value = value_at(vehicle, path)
      valid_value?(type, value) and storable?(path, value)
    end)
    |> Enum.map(fn {path, _type} -> Enum.join(path, ".") end)
  end

  defp storable?(_path, nil), do: true

  defp storable?(path, value) do
    case Map.fetch(@stored_ranges, path) do
      {:ok, {limit, stored_as}} -> within?(stored_value(value, stored_as), limit)
      :error -> true
    end
  end

  defp stored_value(value, :as_is), do: value

  defp stored_value(value, {:cast, type}) do
    {:ok, value} = Ecto.Type.cast(type, value)
    value
  end

  defp stored_value(value, {module, fun, args}), do: apply(module, fun, [value | args])

  # PostgreSQL rounds to the scale half away from zero, as Decimal's :half_up
  # does, before it checks the precision: 999.95 overflows numeric(4,1).
  # Ecto casts a float with Decimal.from_float/1, as done here.
  defp within?(value, {:numeric, precision, scale}) do
    value
    |> to_decimal()
    |> Decimal.round(scale, :half_up)
    |> Decimal.abs()
    |> Decimal.lt?(Decimal.new(1, 1, precision - scale))
  end

  # A UTF-8 database rejects invalid UTF-8 and the NUL byte in any string.
  defp within?(value, :text) when is_binary(value) do
    String.valid?(value) and not String.contains?(value, <<0>>)
  end

  # PostgreSQL counts the characters of a varchar(n), which are code points in
  # a UTF-8 database, and truncates excess characters if all are spaces.
  defp within?(value, {:varchar, max_length}) when is_binary(value) do
    within?(value, @text) and
      value |> String.trim_trailing(" ") |> String.codepoints() |> length() <= max_length
  end

  defp within?(%Decimal{} = value, range), do: within?(Decimal.to_integer(value), range)
  defp within?(value, range) when is_integer(value), do: value in range

  defp to_decimal(%Decimal{} = value), do: value
  defp to_decimal(value) when is_integer(value), do: Decimal.new(value)
  defp to_decimal(value) when is_float(value), do: Decimal.from_float(value)

  defp value_at(value, []), do: value
  defp value_at(nil, _path), do: nil
  defp value_at(value, [key | path]) when is_map(value), do: value_at(Map.get(value, key), path)
  defp value_at(_value, _path), do: nil

  defp valid_value?(_type, nil), do: true
  defp valid_value?(:integer, value), do: is_integer(value)
  defp valid_value?(:number, value), do: is_number(value) or match?(%Decimal{}, value)
  defp valid_value?(:boolean, value), do: is_boolean(value)
  defp valid_value?(:string, value), do: is_binary(value)

  defp valid_value?(:castable_integer, value) do
    match?({:ok, _integer}, Ecto.Type.cast(:integer, value))
  end
end
