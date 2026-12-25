defmodule TeslaMate.Contract.ElevationRepair do
  @moduledoc """
  Adding the terrain elevation that positions of drives lack, which TeslaMate
  does when it starts and every six hours.

  `given`: `now` and `terrain`, what the elevation data answers by coordinates
  (`"52.5,13.4"`): the elevation, null for a place without data, or
  `{"error": <reason>}`; `unavailable` means that it cannot be asked at the
  moment, and a lookup of other coordinates fails the case. The result lists
  the coordinates that were looked up, in this order.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.Contract
  alias TeslaMate.Terrain.Repair

  defmodule Source do
    @moduledoc "Answers in place of `TeslaMate.Terrain`."
    use Agent

    def start_link(answers), do: Agent.start_link(fn -> {answers, []} end, name: __MODULE__)

    def await_elevation({latitude, longitude}) do
      Agent.get_and_update(__MODULE__, fn {answers, asked} ->
        place = "#{latitude},#{longitude}"

        answer =
          case Map.fetch!(answers, place) do
            %{"error" => reason} -> {:error, String.to_atom(reason)}
            elevation -> {:ok, elevation}
          end

        {answer, {answers, [place | asked]}}
      end)
    end

    def asked, do: Agent.get(__MODULE__, fn {_answers, asked} -> Enum.reverse(asked) end)
  end

  defmodule Clock do
    @moduledoc "The time of the case."
    use Agent

    def start_link(now), do: Agent.start_link(fn -> now end, name: __MODULE__)
    def utc_now, do: Agent.get(__MODULE__, & &1)
  end

  @impl true
  def run(given) do
    [now, terrain] = Contract.take!(given, ["now", "terrain"])
    {:ok, now, 0} = DateTime.from_iso8601(now <> ".000000Z")

    start_supervised!({Source, terrain})
    start_supervised!({Clock, now})
    start_supervised!({Repair, name: __MODULE__, deps_terrain: Source, deps_clock: Clock})
    # The pass runs before any other message, so it is over when this returns.
    :sys.get_state(__MODULE__, :infinity)

    Source.asked()
  end
end
