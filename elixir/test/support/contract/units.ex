defmodule TeslaMate.Contract.Units do
  @moduledoc """
  Conversions between the units Tesla reports, the metric ones TeslaMate
  stores and those it shows.

  `given`: `convert`, the name of the conversion, the `value` and, for those
  that round to a chosen precision, the number of `digits`. `stored` is true
  for a value as the database holds it, a decimal instead of a float.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Convert}

  @impl true
  def run(given) do
    [conversion, value, digits, stored?] =
      Contract.take!(given, ["convert", "value"], ["digits", "stored"])

    value = if stored?, do: Decimal.from_float(value), else: value

    case conversion do
      "mph_to_kmh" -> Convert.mph_to_kmh(value)
      "miles_to_km" -> Convert.miles_to_km(value, digits)
      "km_to_miles" -> Convert.km_to_miles(value, digits)
      "m_to_ft" -> Convert.m_to_ft(value)
      "ft_to_m" -> Convert.ft_to_m(value)
      "celsius_to_fahrenheit" -> Convert.celsius_to_fahrenheit(value, digits)
      "duration" -> value |> Convert.sec_to_str() |> Enum.join(" ")
    end
  end
end
