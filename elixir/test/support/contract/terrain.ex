defmodule TeslaMate.Contract.Terrain do
  @moduledoc """
  Looking up the terrain elevation of a position, which every car shares.

  `given`: `source`, what the elevation data answers to one lookup after the
  other: `{"elevation": <m or null>}`, `{"error": <reason>}` or `{"crash": true}`,
  with `"slow": true` only after the time a lookup may take; and `steps`:

    * `"look_up"` — a car asks for the elevation and waits only briefly
    * `"await"` — the elevation of a stored position is asked for, which waits
      as long as it takes
    * `"finish"` — the slow lookup gets its answer
    * `"down"` — the lookups are not running, as while they are started again
    * `{"await_during": ["look_up", ...]}` — steps that run while a position
      waits for the slow lookup; an `await` among them waits, too

  A car waits 50 ms here, with `default_time: true` as long as in production.
  `disabled` turns the lookups off. The result lists the outcome of each step
  and how often the elevation data was asked.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1, start_supervised!: 2, stop_supervised: 1]

  alias TeslaMate.{Contract, Terrain}

  @name __MODULE__
  @timeout_ms 50

  defmodule Source do
    @moduledoc "The elevation data: a slow answer is held back until `finish/1`."
    use Agent

    def start_link(answers),
      do: Agent.start_link(fn -> %{answers: answers, asked: 0, held: nil} end, name: __MODULE__)

    def get_elevation(_lat, _lng, _opts) do
      caller = self()

      answer =
        Agent.get_and_update(__MODULE__, fn %{answers: [answer | rest]} = state ->
          held = if answer["slow"], do: caller, else: state.held
          {answer, %{state | answers: rest, asked: state.asked + 1, held: held}}
        end)

      if answer["slow"] do
        receive do
          :finish -> answer(answer)
        end
      else
        answer(answer)
      end
    end

    defp answer(%{"crash" => true}), do: raise("the elevation data is damaged")
    defp answer(%{"error" => reason}), do: {:error, String.to_atom(reason)}
    defp answer(%{"elevation" => elevation}), do: {:ok, elevation}

    def finish, do: __MODULE__ |> Agent.get(& &1.held) |> send(:finish)
    def asked, do: Agent.get(__MODULE__, & &1.asked)
  end

  @impl true
  def run(given) do
    [source, steps, disabled, default_time?] =
      Contract.take!(given, ["source", "steps"], ["disabled", "default_time"])

    # The breaker outlives a case: failures of an earlier one must not count.
    :fuse.remove(@name)
    start_supervised!({Source, source})

    opts = [name: @name, disabled: disabled || false, deps_srtm: Source]
    opts = if default_time?, do: opts, else: [timeout: @timeout_ms] ++ opts
    start_supervised!({Terrain, opts}, id: @name)

    %{steps: Enum.map(steps, &step/1), asked: Source.asked()}
  end

  @impl true
  def logged(message), do: String.replace(message, inspect(@name), inspect(Terrain))

  defp step("look_up"), do: @name |> Terrain.get_elevation({52.5, 13.4}) |> outcome()
  defp step("await"), do: @name |> Terrain.await_elevation({52.5, 13.4}) |> outcome()

  defp step("down") do
    :ok = stop_supervised(@name)
    "ok"
  end

  defp step("finish") do
    Source.finish()
    wait_until_ready()
    "ok"
  end

  defp step(%{"await_during" => steps}) do
    awaiting = Task.async(fn -> step("await") end)
    wait_until_waiting()

    meanwhile =
      Enum.map(steps, fn
        "await" -> Task.async(fn -> step("await") end)
        step -> step(step)
      end)

    # Every call made meanwhile has arrived.
    :sys.get_state(@name)
    Source.finish()
    awaited = Task.await(awaiting)

    %{
      meanwhile:
        Enum.map(meanwhile, fn outcome ->
          if is_struct(outcome, Task), do: Task.await(outcome), else: outcome
        end),
      awaited: awaited
    }
  end

  defp wait_until_ready, do: wait_until(&match?({:ready, _data}, &1))
  defp wait_until_waiting, do: wait_until(&match?({{:waiting, _ref, _from}, _data}, &1))

  defp wait_until(reached?, attempts \\ 500)
  defp wait_until(_reached?, 0), do: raise("Terrain does not get there")

  defp wait_until(reached?, attempts) do
    unless reached?.(:sys.get_state(@name)) do
      Process.sleep(2)
      wait_until(reached?, attempts - 1)
    end
  end

  defp outcome({:ok, elevation}), do: %{elevation: elevation}
  defp outcome({:error, reason}) when is_atom(reason), do: %{error: reason}
  defp outcome({:error, {%RuntimeError{}, _stacktrace}}), do: %{error: "crashed"}
end
