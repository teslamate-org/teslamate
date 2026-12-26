defmodule TeslaMate.Contract.Timers do
  @moduledoc """
  The timers a process sets, for contracts on when TeslaMate does something: a
  case reads the time from the call and does not wait for it.
  """

  @functions [
    {:erlang, :send_after, 3},
    {:erlang, :send_after, 4},
    {:erlang, :start_timer, 3},
    {:erlang, :start_timer, 4},
    {:timer, :send_interval, 2},
    {:timer, :send_interval, 3}
  ]

  @doc """
  Runs `fun`, which returns the process that sets the timers and may start it.
  Returns this process and its timers in order: `%{ms: ..., message: ...}`, with
  `repeats: true` for an interval.
  """
  def set_by(fun) when is_function(fun, 0) do
    trace(:new_processes, [:call], fn session ->
      pid = fun.()
      # Handled once the process has started, and with it every call before.
      :sys.get_state(pid)
      {pid, for({^pid, timer} <- collect(session, pid), do: timer)}
    end)
  end

  @doc """
  Runs `fun` while the timers of `pid` and of the processes it starts are
  recorded. `fun` gets a function that returns those set since its last call, as
  `{<pid that set it>, <timer>}`. To end a time limit at once, send its message to
  that process.
  """
  def record(pid, fun) when is_pid(pid) and is_function(fun, 1) do
    trace(pid, [:call, :set_on_spawn], fn session -> fun.(fn -> collect(session, :all) end) end)
  end

  defp trace(processes, flags, fun) do
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      for function <- @functions, do: :trace.function(session, function, true, [])
      :trace.process(session, processes, true, flags)
      fun.(session)
    after
      :trace.session_destroy(session)
    end
  end

  defp collect(session, processes),
    do: collect(processes, :trace.delivered(session, processes), [])

  defp collect(processes, flush, timers) do
    receive do
      {:trace, pid, :call, {_module, function, arguments}} ->
        collect(processes, flush, [{pid, timer(function, arguments)} | timers])

      {:trace_delivered, ^processes, ^flush} ->
        Enum.reverse(timers)
    end
  end

  defp timer(:send_interval, [ms, message]), do: %{ms: ms, message: message, repeats: true}
  defp timer(:send_interval, [ms, _pid, message]), do: timer(:send_interval, [ms, message])
  defp timer(_function, [ms, _pid, message | _opts]), do: %{ms: ms, message: message}
end
