defmodule TeslaMate.Contract.AddressRepair do
  @moduledoc """
  Looking up the addresses that drives and charging processes lack, which
  TeslaMate does when it starts and once an hour.

  `given`: `lookups`, what the geocoder answers by coordinates (`"52.5,13.4"`):
  the address, `{"error": <reason>}` if the request failed or
  `{"error": {"geocoding_failed": <reason>}}` if the server answered with an
  error. A lookup of other coordinates fails the case. `per_pass` limits the drives
  and the charging processes of a pass, as during an import. The result lists the
  coordinates that were `looked_up`, in this order. With `again: true` the next
  pass follows, and `every_h` says every how many hours one runs.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock

  alias TeslaMate.{Contract, Repair}
  alias TeslaMate.Contract.Timers

  @impl true
  def run(given) do
    [lookups, again?, per_pass] = Contract.take!(given, ["lookups"], ["again", "per_pass"])
    test = self()
    # The breaker outlives a case and is that of every test: failures of an
    # earlier case must not count, and those of this one must not stay.
    :fuse.remove(:addr_fuse)
    on_exit(fn -> :fuse.remove(:addr_fuse) end)

    reverse_lookup = fn lat, lng, _language ->
      place = "#{Decimal.normalize(lat)},#{Decimal.normalize(lng)}"
      send(test, {:looked_up, place})

      case Map.fetch!(lookups, place) do
        %{"error" => %{"geocoding_failed" => reason}} -> {:error, {:geocoding_failed, reason}}
        %{"error" => reason} -> {:error, reason}
        address -> {:ok, Map.new(address, fn {k, v} -> {String.to_atom(k), v} end)}
      end
    end

    with_mocks [{GeocoderMock, [:passthrough], reverse_lookup: reverse_lookup}] do
      # The run is queued on start, so it is over when this returns.
      opts = if per_pass, do: [limit: per_pass], else: []
      {repair, timers} = Timers.set_by(fn -> start_supervised!({Repair, opts}) end)
      # The other ones are time limits of the database.
      [next] = Enum.filter(timers, &(&1.message == :repair))

      if again? do
        send(repair, next.message)
        # The message queues the pass: it is over after the second time.
        for _n <- 1..2, do: :sys.get_state(repair, :infinity)
        %{looked_up: looked_up(), every_h: next.ms / 3_600_000}
      else
        %{looked_up: looked_up()}
      end
    end
  end

  defp looked_up do
    receive do
      {:looked_up, place} -> [place | looked_up()]
    after
      0 -> []
    end
  end
end
