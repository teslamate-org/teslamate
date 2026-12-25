defmodule TeslaMate.Contract.AddressRepair do
  @moduledoc """
  Looking up the addresses that drives and charging processes lack, which
  TeslaMate does when it starts and once an hour.

  `given`: `lookups`, what the geocoder answers by coordinates (`"52.5,13.4"`):
  the address, `{"error": <reason>}` if the request failed or
  `{"error": {"geocoding_failed": <reason>}}` if the server answered with an
  error. A lookup of other coordinates fails the case. The result is `"ok"`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock

  alias TeslaMate.{Contract, Repair}

  @impl true
  def run(given) do
    [lookups] = Contract.take!(given, ["lookups"])
    # The breaker outlives a case and is that of every test: failures of an
    # earlier case must not count, and those of this one must not stay.
    :fuse.remove(:addr_fuse)
    on_exit(fn -> :fuse.remove(:addr_fuse) end)

    reverse_lookup = fn lat, lng, _language ->
      case Map.fetch!(lookups, "#{Decimal.normalize(lat)},#{Decimal.normalize(lng)}") do
        %{"error" => %{"geocoding_failed" => reason}} -> {:error, {:geocoding_failed, reason}}
        %{"error" => reason} -> {:error, reason}
        address -> {:ok, Map.new(address, fn {k, v} -> {String.to_atom(k), v} end)}
      end
    end

    with_mocks [{GeocoderMock, [:passthrough], reverse_lookup: reverse_lookup}] do
      start_supervised!({Repair, []})
      # The run is queued on start, so it is over when this returns.
      :sys.get_state(Repair, :infinity)
      "ok"
    end
  end
end
