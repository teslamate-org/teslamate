defmodule TeslaMate.Import.RowValidatorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias TeslaMate.Import.{RejectedRow, RejectionReport, RowValidator}

  @valid_row %{
    "Date" => "2018-01-01 10:00:00",
    "vehicle_id" => "1111111111",
    "display_name" => "Resilient",
    "vin" => "1YYSA1YYYFF08YYYY",
    "id" => "42",
    "state" => "online",
    "latitude" => "51.5000",
    "longitude" => "-0.1200",
    "shift_state" => "D",
    "speed" => "10.5",
    "power" => "1",
    "odometer" => "1000.0",
    "battery_level" => "60",
    "usable_battery_level" => "60",
    "ideal_battery_range" => "200.0",
    "est_battery_range" => "195.0",
    "battery_range" => "198.0"
  }

  test "accepts a row with values used by the importer" do
    assert {:ok, %TeslaApi.Vehicle{}} = RowValidator.parse(@valid_row, "Etc/UTC")
  end

  test "rounds fractional battery levels after validating the row date" do
    assert {:ok, vehicle} =
             @valid_row
             |> Map.put("battery_level", "28.01")
             |> Map.put("usable_battery_level", "28.5")
             |> RowValidator.parse("Etc/UTC")

    assert vehicle.charge_state.battery_level == 28
    assert vehicle.charge_state.usable_battery_level == 29
  end

  test "reports invalid typed fields without retaining their values" do
    private_value = "PRIVATE_COORDINATE_SENTINEL"

    assert {:error, :invalid_fields, fields} =
             @valid_row
             |> Map.put("latitude", private_value)
             |> Map.put("longitude", "PRIVATE_LONGITUDE_SENTINEL")
             |> RowValidator.parse("Etc/UTC")

    assert "drive_state.latitude" in fields
    assert "drive_state.longitude" in fields
    refute inspect(fields) =~ private_value
  end

  test "reports an invalid date without retaining its value" do
    assert {:error, :invalid_date, ["Date"]} =
             @valid_row
             |> Map.put("Date", "PRIVATE_INVALID_DATE_SENTINEL")
             |> RowValidator.parse("Etc/UTC")
  end

  test "rejects invalid booleans instead of converting them to nil" do
    assert {:error, :invalid_fields, fields} =
             @valid_row
             |> Map.put("battery_heater_on", "PRIVATE_BOOLEAN_SENTINEL")
             |> RowValidator.parse("Etc/UTC")

    assert fields == ["charge_state.battery_heater_on"]
    refute inspect(fields) =~ "PRIVATE_BOOLEAN_SENTINEL"
  end

  test "accepts legacy numeric boolean flags" do
    assert {:ok, vehicle} =
             @valid_row
             |> Map.put("is_front_defroster_on", "3")
             |> Map.put("battery_heater", "1")
             |> Map.put("battery_heater_no_power", "0")
             |> RowValidator.parse("Etc/UTC")

    assert vehicle.climate_state.is_front_defroster_on
    assert vehicle.climate_state.battery_heater
    refute vehicle.climate_state.battery_heater_no_power
  end

  test "rejects ambiguous local timestamps" do
    assert {:error, :ambiguous_local_time, ["Date"]} =
             @valid_row
             |> Map.put("Date", "2018-10-28 02:30:00")
             |> RowValidator.parse("Europe/Berlin")
  end

  test "rejects nonexistent local timestamps" do
    assert {:error, :nonexistent_local_time, ["Date"]} =
             @valid_row
             |> Map.put("Date", "2018-03-25 02:30:00")
             |> RowValidator.parse("Europe/Berlin")
  end

  test "does not log unknown source values" do
    private_value = "PRIVATE_UNKNOWN_COLUMN_SENTINEL"
    previous_level = Logger.level()
    Logger.configure(level: :debug)

    log =
      try do
        capture_log([level: :debug], fn ->
          assert {:ok, %TeslaApi.Vehicle{}} =
                   @valid_row
                   |> Map.put("unknown_column", private_value)
                   |> RowValidator.parse("Etc/UTC")
        end)
      after
        Logger.configure(level: previous_level)
      end

    assert log =~ "unknown_column"
    refute log =~ private_value
  end

  test "keeps exact totals while bounding report details" do
    report =
      Enum.reduce(1..105, %RejectionReport{}, fn row, report ->
        RejectionReport.record(
          report,
          RejectedRow.new("/private/import/TeslaFi12018.csv", row, :parse_error)
        )
      end)

    assert report.count == 105
    assert length(report.examples) == RejectionReport.max_examples()
    assert RejectionReport.truncated?(report)
    assert Enum.map(report.examples, & &1.row) == Enum.to_list(1..100)
  end

  test "rejected-row metadata contains no source values or directory path" do
    rejected =
      RejectedRow.new(
        "/private/import/TeslaFi12018.csv",
        3,
        :invalid_fields,
        ["drive_state.latitude"]
      )

    assert rejected.file == "TeslaFi12018.csv"
    refute inspect(rejected) =~ "/private/import"
    refute Map.has_key?(Map.from_struct(rejected), :raw_row)
  end

  test "bounds and normalizes invalid field names" do
    fields = Enum.map(12..1//-1, &"field.#{&1}") ++ ["field.1"]

    rejected =
      RejectedRow.new("TeslaFi12018.csv", 3, :invalid_fields, fields)

    assert length(rejected.fields) == 8
    assert rejected.fields == Enum.sort(rejected.fields)
    assert Enum.uniq(rejected.fields) == rejected.fields
  end

  describe "values beyond the range of their integer column" do
    test "rejects a smallint value outside -32768..32767" do
      for {field, path} <- [
            {"power", "drive_state.power"},
            {"battery_level", "charge_state.battery_level"},
            {"usable_battery_level", "charge_state.usable_battery_level"}
          ] do
        assert {:ok, _} = @valid_row |> Map.put(field, "32767") |> RowValidator.parse("Etc/UTC")
        assert {:ok, _} = @valid_row |> Map.put(field, "-32768") |> RowValidator.parse("Etc/UTC")

        for value <- ["32768", "-32769", "276156"] do
          assert {:error, :invalid_fields, [^path]} =
                   @valid_row |> Map.put(field, value) |> RowValidator.parse("Etc/UTC")
        end
      end
    end

    test "rejects charger values outside the smallint range" do
      for field <- ~w(charger_actual_current charger_phases charger_pilot_current
                      charger_power charger_voltage) do
        assert {:ok, _} = @valid_row |> Map.put(field, "32767") |> RowValidator.parse("Etc/UTC")

        assert {:error, :invalid_fields, ["charge_state." <> ^field]} =
                 @valid_row |> Map.put(field, "32768") |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects a speed whose km/h value exceeds the smallint range" do
      # Stored as km/h: 20360.4 mph are 32767 km/h, 20361 mph are 32768 km/h.
      assert TeslaMate.Convert.mph_to_kmh(20360.4) == 32_767
      assert TeslaMate.Convert.mph_to_kmh(20361) == 32_768

      assert {:ok, _} = @valid_row |> Map.put("speed", "20360.4") |> RowValidator.parse("Etc/UTC")

      assert {:ok, _} =
               @valid_row |> Map.put("speed", "-20360.4") |> RowValidator.parse("Etc/UTC")

      assert {:error, :invalid_fields, ["drive_state.speed"]} =
               @valid_row |> Map.put("speed", "20361") |> RowValidator.parse("Etc/UTC")
    end

    test "rejects a fan status outside the integer range" do
      assert {:ok, _} =
               @valid_row |> Map.put("fan_status", "2147483647") |> RowValidator.parse("Etc/UTC")

      assert {:ok, _} =
               @valid_row
               |> Map.put("fan_status", "-2147483648")
               |> RowValidator.parse("Etc/UTC")

      assert {:error, :invalid_fields, ["climate_state.fan_status"]} =
               @valid_row |> Map.put("fan_status", "2147483648") |> RowValidator.parse("Etc/UTC")
    end

    test "rejects a value that overflows its numeric column once rounded to the scale" do
      # numeric(p,s) holds abs(round(value, s)) < 10^(p - s); PostgreSQL rounds
      # half away from zero first, so 999.95 becomes 1000.0 in numeric(4,1).
      for {field, path, storable, unstorable} <- [
            {"outside_temp", "climate_state.outside_temp", "999.94", "999.95"},
            {"inside_temp", "climate_state.inside_temp", "-999.94", "-999.95"},
            {"driver_temp_setting", "climate_state.driver_temp_setting", "999.9", "1000"},
            {"passenger_temp_setting", "climate_state.passenger_temp_setting", "999.9", "1000"},
            {"tpms_pressure_fl", "vehicle_state.tpms_pressure_fl", "999.94", "999.95"},
            {"tpms_pressure_fr", "vehicle_state.tpms_pressure_fr", "999.94", "999.95"},
            {"tpms_pressure_rl", "vehicle_state.tpms_pressure_rl", "999.94", "999.95"},
            {"tpms_pressure_rr", "vehicle_state.tpms_pressure_rr", "999.94", "999.95"},
            {"charge_energy_added", "charge_state.charge_energy_added", "999999.994",
             "999999.995"},
            {"latitude", "drive_state.latitude", "99.9999994", "99.9999995"},
            {"longitude", "drive_state.longitude", "-999.9999994", "-999.9999995"}
          ] do
        assert {:ok, _} =
                 @valid_row |> Map.put(field, storable) |> RowValidator.parse("Etc/UTC")

        assert {:error, :invalid_fields, [^path]} =
                 @valid_row |> Map.put(field, unstorable) |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects a range whose km value overflows numeric(6,2)" do
      # Stored in km: 6213.707 mi are 9999.99 km, 6213.71 mi are 10000.00 km.
      assert TeslaMate.Convert.miles_to_km(6213.707, 2) == 9999.99
      assert TeslaMate.Convert.miles_to_km(6213.71, 2) == 10_000.0

      for {field, path} <- [
            {"battery_range", "charge_state.battery_range"},
            {"ideal_battery_range", "charge_state.ideal_battery_range"},
            {"est_battery_range", "charge_state.est_battery_range"}
          ] do
        assert {:ok, _} =
                 @valid_row |> Map.put(field, "6213.707") |> RowValidator.parse("Etc/UTC")

        assert {:ok, _} =
                 @valid_row |> Map.put(field, "-6213.707") |> RowValidator.parse("Etc/UTC")

        assert {:error, :invalid_fields, [^path]} =
                 @valid_row |> Map.put(field, "6213.71") |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects a vehicle_id outside the bigint range" do
      for value <- ["9223372036854775807", "-9223372036854775808"] do
        assert {:ok, %TeslaApi.Vehicle{vehicle_id: vehicle_id}} =
                 @valid_row |> Map.put("vehicle_id", value) |> RowValidator.parse("Etc/UTC")

        assert vehicle_id == String.to_integer(value)
      end

      for value <- ["9223372036854775808", "-9223372036854775809"] do
        assert {:error, :invalid_fields, ["vehicle_id"]} =
                 @valid_row |> Map.put("vehicle_id", value) |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects a configured fallback vehicle ID outside the bigint range" do
      previous = System.get_env("TESLAFI_IMPORT_VEHICLE_ID")

      on_exit(fn ->
        if previous,
          do: System.put_env("TESLAFI_IMPORT_VEHICLE_ID", previous),
          else: System.delete_env("TESLAFI_IMPORT_VEHICLE_ID")
      end)

      row = Map.put(@valid_row, "vehicle_id", "")

      System.put_env("TESLAFI_IMPORT_VEHICLE_ID", "9223372036854775807")

      assert {:ok, %TeslaApi.Vehicle{vehicle_id: "9223372036854775807"}} =
               RowValidator.parse(row, "Etc/UTC")

      System.put_env("TESLAFI_IMPORT_VEHICLE_ID", "9223372036854775808")
      assert {:error, :invalid_fields, ["vehicle_id"]} = RowValidator.parse(row, "Etc/UTC")
    end
  end

  describe "values beyond the length of their varchar column" do
    # PostgreSQL counts the characters of a varchar(n) as code points: the
    # grapheme "e\u0301" (e and a combining acute accent) counts as two, the
    # code point "\u00e9" as one, regardless of its two UTF-8 bytes.
    @fields [
      {"conn_charge_cable", "charge_state.conn_charge_cable"},
      {"fast_charger_brand", "charge_state.fast_charger_brand"},
      {"fast_charger_type", "charge_state.fast_charger_type"},
      {"car_version", "vehicle_state.car_version"}
    ]

    test "accepts 255 code points" do
      for {field, _path} <- @fields,
          value <- [
            String.duplicate("x", 255),
            String.duplicate("\u00e9", 255),
            "e\u0301" <> String.duplicate("x", 253)
          ] do
        assert {:ok, _} = @valid_row |> Map.put(field, value) |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects 256 code points" do
      for {field, path} <- @fields,
          value <- [
            String.duplicate("x", 256),
            String.duplicate("\u00e9", 256),
            "e\u0301" <> String.duplicate("x", 254)
          ] do
        assert {:error, :invalid_fields, [^path]} =
                 @valid_row |> Map.put(field, value) |> RowValidator.parse("Etc/UTC")
      end
    end

    test "accepts excess characters that are all spaces, as PostgreSQL truncates them" do
      for {field, path} <- @fields do
        assert {:ok, _} =
                 @valid_row
                 |> Map.put(field, String.duplicate("x", 255) <> "  ")
                 |> RowValidator.parse("Etc/UTC")

        assert {:error, :invalid_fields, [^path]} =
                 @valid_row
                 |> Map.put(field, String.duplicate("x", 255) <> " x")
                 |> RowValidator.parse("Etc/UTC")
      end
    end
  end

  describe "strings PostgreSQL cannot store" do
    # Every string field the import stores, in a text or varchar column.
    @stored_strings [
      {"vin", "vin"},
      {"display_name", "display_name"},
      {"vehicle_name", "display_name"},
      {"trim_badging", "vehicle_config.trim_badging"},
      {"exterior_color", "vehicle_config.exterior_color"},
      {"wheel_type", "vehicle_config.wheel_type"},
      {"spoiler_type", "vehicle_config.spoiler_type"},
      {"conn_charge_cable", "charge_state.conn_charge_cable"},
      {"fast_charger_brand", "charge_state.fast_charger_brand"},
      {"fast_charger_type", "charge_state.fast_charger_type"},
      {"car_version", "vehicle_state.car_version"}
    ]

    test "rejects invalid UTF-8" do
      for {field, path} <- @stored_strings, value <- ["a\xFFb", "caf\xC3", "\xC0\xAF"] do
        assert {:error, :invalid_fields, [^path]} =
                 @valid_row |> Map.put(field, value) |> RowValidator.parse("Etc/UTC")
      end
    end

    test "rejects a NUL byte" do
      for {field, path} <- @stored_strings do
        assert {:error, :invalid_fields, [^path]} =
                 @valid_row |> Map.put(field, "a\0b") |> RowValidator.parse("Etc/UTC")
      end
    end

    test "accepts valid multi-byte UTF-8" do
      for {field, _path} <- @stored_strings, value <- ["Café", "日本語", "e\u0301", "🚗⚡"] do
        assert {:ok, _} = @valid_row |> Map.put(field, value) |> RowValidator.parse("Etc/UTC")
      end
    end
  end

  test "accepts numeric-looking values of string fields" do
    assert {:ok, vehicle} =
             @valid_row
             |> Map.merge(%{
               "trim_badging" => "85",
               "car_version" => "2019.40",
               "display_name" => "True",
               "vin" => "12345"
             })
             |> RowValidator.parse("Etc/UTC")

    assert %TeslaApi.Vehicle{
             vin: "12345",
             display_name: "True",
             vehicle_config: %{trim_badging: "85"},
             vehicle_state: %{car_version: "2019.40"}
           } = vehicle
  end
end
