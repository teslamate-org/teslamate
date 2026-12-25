defmodule TeslaMate.Contract.RequestSpacing do
  @moduledoc """
  How far apart the requests to Nominatim are, whoever makes them.

  `given`: `asked_at_ms`, the times at which requests are asked for. Each one
  is over at once. The result lists when they start.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Locations, Mutex}

  @impl true
  def run(given) do
    [times] = Contract.take!(given, ["asked_at_ms"])
    clock = start_supervised!({Agent, fn -> 0 end})

    options =
      Keyword.merge(Locations.nominatim_mutex(),
        name: __MODULE__,
        clock: fn -> Agent.get(clock, & &1) end,
        pause: fn ms -> Agent.update(clock, &(&1 + ms)) end
      )

    start_supervised!({Mutex, options})

    for time <- times do
      Agent.update(clock, &max(&1, time))
      Mutex.run(__MODULE__, fn -> Agent.get(clock, & &1) end)
    end
  end
end
