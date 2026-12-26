defmodule TeslaMate.Contract.RequestSpacing do
  @moduledoc """
  How far apart the requests to Nominatim are, whoever makes them.

  `given` is one of

    * `asked_at_ms`, the times at which requests are asked for. Each one is over
      at once.
    * `asked_at_once`, requests of different callers. All but the first are
      asked for while the first one runs. Each `takes_ms`, and may be cut
      short: `fails`, `caller_goes_down` while the request runs, or
      `gives_up`: its caller goes down while it still waits.

  The result lists when they start, null for one that never does.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Locations, Mutex}

  @deadline_ms 1_000

  @impl true
  def run(given) do
    [times, callers] = Contract.take!(given, [], ["asked_at_ms", "asked_at_once"])
    clock = start_supervised!({Agent, fn -> 0 end})

    options =
      Keyword.merge(Locations.nominatim_mutex(),
        name: __MODULE__,
        clock: fn -> now(clock) end,
        pause: &pass(clock, &1)
      )

    start_supervised!({Mutex, options})
    if times, do: one_by_one(times, clock), else: at_once(callers, clock)
  end

  defp one_by_one(times, clock) do
    for time <- times do
      Agent.update(clock, &max(&1, time))
      Mutex.run(__MODULE__, fn -> now(clock) end)
    end
  end

  defp at_once([first | others], clock) do
    first = {first, ask(clock)}
    first_start = started(first)
    others = for caller <- others, do: {caller, ask_and_wait(clock)}
    for {%{"gives_up" => true}, pid} <- others, do: stop(pid, :kill)

    {starts, _previous} =
      Enum.map_reduce(others, first, fn
        {%{"gives_up" => true}, _pid}, previous ->
          {nil, previous}

        caller, previous ->
          finish(previous, clock)
          {started(caller), caller}
      end)

    [first_start | starts]
  end

  defp ask(clock) do
    test = self()

    spawn(fn ->
      Mutex.run(__MODULE__, fn ->
        send(test, {:started, self(), now(clock)})

        receive do
          :answered -> :ok
          :fails -> exit(:request_failed)
        end
      end)
    end)
  end

  defp ask_and_wait(clock) do
    before = waiting()
    pid = ask(clock)
    wait_until(fn -> waiting() == before + 1 end)
    pid
  end

  defp started({_caller, pid}) do
    receive do
      {:started, ^pid, ms} -> ms
    after
      @deadline_ms -> raise "a request does not get its turn"
    end
  end

  defp finish({caller, pid}, clock) do
    pass(clock, Map.get(caller, "takes_ms", 0))

    case caller do
      %{"caller_goes_down" => true} -> stop(pid, :kill)
      %{"fails" => true} -> send(pid, :fails)
      %{} -> send(pid, :answered)
    end
  end

  defp stop(pid, reason) do
    ref = Process.monitor(pid)
    Process.exit(pid, reason)
    receive do: ({:DOWN, ^ref, :process, ^pid, _reason} -> :ok)
    # The mutex has heard of it, too.
    :sys.get_state(__MODULE__)
  end

  defp waiting, do: :queue.len(:sys.get_state(__MODULE__).waiting)

  defp wait_until(reached?, attempts \\ 500)
  defp wait_until(_reached?, 0), do: raise("the request is not asked for")
  defp wait_until(reached?, n), do: reached?.() || wait_until(reached?, n - 1)

  defp now(clock), do: Agent.get(clock, & &1)
  defp pass(clock, ms), do: Agent.update(clock, &(&1 + ms))
end
