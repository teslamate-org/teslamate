defmodule TeslaMate.Contract.LogStates do
  @moduledoc """
  The history of the car's states (`states`).

  `given`: `car`, a label, and one of

    * `start`: `{"state", "date"}`, the car is in this state as of the date
    * `reopen`: true, before an import: the last state continues
    * `complete`: true, after an import: the open state ends where the next one
      starts

  The result is `"ok"` or `{"error": <messages by field>}`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log}
  alias TeslaMate.Contract.Database

  @states %{"online" => :online, "offline" => :offline, "asleep" => :asleep}

  @impl true
  def run(given) do
    [id | operation] = Contract.take!(given, ["car"], ["start", "reopen", "complete"])
    car = id |> Database.id!() |> Log.get_car!()

    case operation do
      [%{"state" => state, "date" => date}, nil, nil] ->
        {:ok, date, 0} = DateTime.from_iso8601(date)
        Log.start_state(car, Map.fetch!(@states, state), date: date)

      [nil, true, nil] ->
        Log.create_current_state(car)

      [nil, nil, true] ->
        Log.complete_current_state(car)
    end
    |> case do
      :ok -> "ok"
      {:ok, %Log.State{}} -> "ok"
      {:error, %Ecto.Changeset{} = changeset} -> %{error: Contract.errors(changeset)}
    end
  end
end
