defmodule TeslaMate.Contract.ElevationRepair do
  @moduledoc """
  Adding the terrain elevation that positions of drives lack, which TeslaMate
  does when it starts and every six hours.

  `given`: `now` and `terrain`, what the elevation data answers by coordinates
  (`"52.5,13.4"`): the elevation, null for a place without data, or
  `{"error": <reason>}`; `unavailable` means that it cannot be asked at the
  moment, and a lookup of other coordinates fails the case. `deleted_meanwhile`
  is a drive that is deleted while its first elevation is looked up. The result
  lists the coordinates that were looked up, in this order. With `again: true`
  the next pass follows: the result is `next_in_h`, the hours until then, and
  what was `looked_up` in both.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.Contract
  alias TeslaMate.Contract.Timers
  alias TeslaMate.Terrain.Repair

  defmodule Source do
    @moduledoc "Answers in place of `TeslaMate.Terrain`."
    use Agent

    alias TeslaMate.Contract.Database
    alias TeslaMate.Repo

    def start_link({answers, deleted_meanwhile}) do
      Agent.start_link(
        fn -> %{answers: answers, asked: [], delete: deleted_meanwhile} end,
        name: __MODULE__
      )
    end

    def await_elevation({latitude, longitude}) do
      Agent.get_and_update(__MODULE__, fn state -> {state.delete, %{state | delete: nil}} end)
      |> delete()

      Agent.get_and_update(__MODULE__, fn state ->
        place = "#{latitude},#{longitude}"

        answer =
          case Map.fetch!(state.answers, place) do
            %{"error" => reason} -> {:error, String.to_atom(reason)}
            elevation -> {:ok, elevation}
          end

        {answer, %{state | asked: [place | state.asked]}}
      end)
    end

    defp delete(nil), do: :ok
    defp delete(drive), do: Repo.query!("DELETE FROM drives WHERE id = $1", [Database.id!(drive)])

    def asked, do: Agent.get(__MODULE__, &Enum.reverse(&1.asked))
  end

  defmodule Clock do
    @moduledoc "The time of the case."
    use Agent

    def start_link(now), do: Agent.start_link(fn -> now end, name: __MODULE__)
    def utc_now, do: Agent.get(__MODULE__, & &1)
  end

  @impl true
  def run(given) do
    [now, terrain, deleted_meanwhile, again?] =
      Contract.take!(given, ["now", "terrain"], ["deleted_meanwhile", "again"])

    {:ok, now, 0} = DateTime.from_iso8601(now <> ".000000Z")

    start_supervised!({Source, {terrain, deleted_meanwhile}})
    start_supervised!({Clock, now})

    # The pass runs before any other message, so it is over when this returns.
    {repair, timers} =
      Timers.set_by(fn ->
        start_supervised!({Repair, name: __MODULE__, deps_terrain: Source, deps_clock: Clock})
      end)

    # The other ones are time limits of the database.
    [next] = Enum.filter(timers, &(&1.message == :repair))

    if again? do
      send(repair, next.message)
      :sys.get_state(repair, :infinity)
      %{next_in_h: next.ms / 3_600_000, looked_up: Source.asked()}
    else
      Source.asked()
    end
  end
end
