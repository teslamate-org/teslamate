defmodule TeslaMate.Contract.RateLimit do
  @moduledoc """
  When a car is polled again after Tesla answered that there were too many
  requests: not before the time Tesla named is over, whatever asks for a poll
  meanwhile.

  `given`: `car`, a label, `retry_after_s`, the time Tesla named, and `asked_at_s`,
  the seconds after the answer at which something asks for a poll, such as data
  of the stream; an empty list if nothing does. The result lists the seconds at
  which the car is polled until the time is over.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle

  defmodule Tesla do
    @moduledoc "Answers in place of Tesla."
    def get_vehicle_with_state(_id), do: {:error, :timeout}
  end

  @impl true
  def run(given) do
    [car, retry_after, asked_at] = Contract.take!(given, ["car", "retry_after_s", "asked_at_s"])
    car = car |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)

    {:ok, :start, data, _actions} =
      Vehicle.init(car: car, deps_api: Tesla, deps_clock: Vehicle.Clock.Real)

    poll = %Task{ref: make_ref(), pid: self(), owner: self(), mfa: {__MODULE__, :run, 1}}
    answer = {poll.ref, {:error, :too_many_request, retry_after}}

    {:keep_state, data, actions} =
      Vehicle.handle_event(:info, answer, :online, %{data | task: poll})

    timers =
      for {type, ms, event} <- actions, is_integer(ms), do: {ms / 1000, type, event}

    meanwhile = for second <- asked_at, do: {second, :internal, :fetch}

    # Timers that end together end in the order they were set.
    {polls, _data} =
      (timers ++ meanwhile)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map_reduce(data, fn {second, type, event}, data ->
        data = handle(type, event, data)
        if data.task, do: {[second], %{data | task: nil}}, else: {[], data}
      end)

    %{polls_at_s: Enum.uniq(polls)}
  end

  defp handle(type, event, data) do
    case Vehicle.handle_event(type, event, :online, data) do
      {:keep_state, data, {:next_event, type, :fetch}} -> handle(type, :fetch, data)
      {:keep_state, data, _broadcast} -> data
      {:keep_state, data} -> data
    end
  end
end
