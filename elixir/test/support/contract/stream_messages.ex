defmodule TeslaMate.Contract.StreamMessages do
  @moduledoc """
  The streaming connection: what TeslaMate sends to the server, and what it
  makes of the messages it gets.

  `given`: `token` and `vehicle_id` the connection was made with, and
  `events`, one after the other:

    * `{"connected": true}` — the connection is established
    * `{"receive": <message>}` — a message, as JSON; a string is a text that is
      not JSON
    * `{"time_out": true}` — nothing came until `next_action_in_s` was over
    * `{"replace": true}` — `replace_in_s` is over
    * `{"disconnected": <reason>}` — the connection is over: `"replaced"` by
      TeslaMate itself, `"closed"` by the server or `"failed"`
    * `{"stop": true}` — the vehicle does not need the stream any more

  The result lists what followed each event, without what did not occur:

    * `send` — the message sent to the server
    * `deliver` — what the vehicle gets: a frame's values, null for an empty
      one, or the name of an event
    * `next_action_in_s` — the seconds until TeslaMate acts on its own: gives
      up on the silent connection or, after `vehicle_disconnected`, subscribes
      again
    * `replace_in_s` — the seconds until a connection that delivers garbled
      data is replaced
    * `close` — the connection is closed, to be made again at once
    * `connects_again_after_s` — the seconds until a lost connection is made
      again
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.{Auth, Stream}
  alias TeslaMate.Contract

  @impl true
  def run(given) do
    [token, vehicle_id, events] = Contract.take!(given, ["token", "vehicle_id", "events"])
    parent = self()

    state = %Stream.State{
      auth: %Auth{token: token},
      vehicle_id: vehicle_id,
      receiver: &send(parent, {:deliver, &1})
    }

    {outcomes, state} = Enum.map_reduce(events, state, &event(Enum.to_list(&1), &2))
    cancel(state)
    outcomes
  end

  defp event([{"connected", true}], state) do
    {:ok, state} = Stream.handle_connect(nil, state)
    assert_received_subscribe()
    outcome(Stream.handle_info(:subscribe, state), state)
  end

  defp event([{"receive", message}], state) do
    text = if is_binary(message), do: message, else: Jason.encode!(message)
    outcome(Stream.handle_frame({:text, text}, state), state)
  end

  defp event([{"time_out", true}], state) do
    outcome(Stream.handle_info(:timeout, state), state)
  end

  defp event([{"replace", true}], %Stream.State{} = state) do
    outcome(
      Stream.handle_info({:timeout, state.replace_timer, :replace}, state),
      %Stream.State{state | replace_timer: nil}
    )
  end

  defp event([{"stop", true}], state) do
    outcome(Stream.handle_cast(:disconnect, state), state)
  end

  defp event([{"disconnected", reason}], state) do
    reason =
      case reason do
        "replaced" -> {:local, :normal}
        "closed" -> {:remote, :closed}
        "failed" -> %WebSockex.ConnError{original: :econnrefused}
      end

    status = %{reason: reason, attempt_number: 1}

    {us, {:reconnect, %Stream.State{} = state}} =
      :timer.tc(fn -> Stream.handle_disconnect(status, state) end)

    {put_deliveries(%{connects_again_after_s: round(us / 1_000_000)}),
     %Stream.State{state | timer: nil}}
  end

  # The connection subscribes at once, by a message to itself.
  defp assert_received_subscribe do
    receive do
      :subscribe -> :ok
    after
      0 -> raise "the connection does not subscribe"
    end
  end

  defp outcome({:close, %Stream.State{} = state}, before) do
    cancel(before)
    {%{close: true} |> put_deliveries(), %Stream.State{state | timer: nil, replace_timer: nil}}
  end

  defp outcome(result, before) do
    {sent, state} =
      case result do
        {:ok, state} -> {%{}, state}
        {:reply, {:text, text}, state} -> {%{send: Jason.decode!(text)}, state}
      end

    outcome =
      sent
      |> put_seconds(:next_action_in_s, state.timer, before.timer)
      |> put_seconds(:replace_in_s, state.replace_timer, before.replace_timer)
      |> put_deliveries()

    {outcome, state}
  end

  # Only a timer the event has started.
  defp put_seconds(outcome, _key, timer, timer), do: outcome

  defp put_seconds(outcome, key, timer, _before) when is_reference(timer) do
    case Process.read_timer(timer) do
      false -> outcome
      ms -> Map.put(outcome, key, round(ms / 1000))
    end
  end

  defp put_seconds(outcome, _key, nil, _before), do: outcome

  defp put_deliveries(outcome) do
    case deliveries([]) do
      [] -> outcome
      [delivery] -> Map.put(outcome, :deliver, delivery)
    end
  end

  defp deliveries(acc) do
    receive do
      {:deliver, delivery} -> deliveries([delivery(delivery) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp delivery(%Stream.Data{} = data), do: Map.from_struct(data)
  defp delivery({:blind, reason}), do: "blind: #{reason}"
  defp delivery(event), do: event

  defp cancel(state) do
    for timer <- [state.timer, state.replace_timer], is_reference(timer) do
      Process.cancel_timer(timer)
    end
  end
end
