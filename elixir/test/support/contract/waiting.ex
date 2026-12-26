defmodule TeslaMate.Contract.Waiting do
  @moduledoc """
  The time as a car's logger measures it. The characterization scenarios run on
  their own clock; their `polls` hold the intervals as the logger sets them.

  `given` is either an interval, `wait` with its `unit` (`"seconds"` or
  `"minutes"`), or two dates, `from` and `to`. The result is the length of the
  interval in milliseconds, or the whole seconds between the dates.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.Contract
  alias TeslaMate.Vehicles.Vehicle.Clock

  @units %{"seconds" => :seconds, "minutes" => :minutes}

  @impl true
  def run(given) do
    case Contract.take!(given, [], ["wait", "unit", "from", "to"]) do
      [wait, unit, nil, nil] -> %{ms: Clock.Real.fetch_timeout(wait, Map.fetch!(@units, unit))}
      [nil, nil, from, to] -> %{seconds: Clock.Real.diff_seconds(date(to), date(from))}
    end
  end

  defp date(text) do
    {:ok, date, 0} = DateTime.from_iso8601(text)
    date
  end
end
