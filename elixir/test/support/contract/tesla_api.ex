defmodule TeslaMate.Contract.TeslaApi do
  @moduledoc """
  Requests to Tesla's owner API and what their answers mean.

  `given`: `operation` is `list_vehicles`, `get_vehicle` or `get_vehicle_data`,
  `token` the access token and `id` the vehicle's id (all but the list).

  The result is `{"ok": <vehicles>}` or `{"error": <reason>}` with the
  `message` that goes with the reason, if any: for `too_many_request` the
  seconds to wait. An answer that cannot be read has none. A vehicle is shown by its identity and the names of the
  states its answer brought.
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.{Auth, Vehicle}
  alias TeslaMate.Contract

  @states ~w(charge_state climate_state drive_state vehicle_config vehicle_state)a

  @impl true
  def run(given) do
    [operation, token, id] = Contract.take!(given, ["operation", "token"], ["id"])
    auth = %Auth{token: token}

    case operation do
      "list_vehicles" -> Vehicle.list(auth)
      "get_vehicle" -> Vehicle.get(auth, id)
      "get_vehicle_data" -> Vehicle.get_with_state(auth, id)
    end
    |> case do
      {:ok, vehicles} when is_list(vehicles) -> %{ok: Enum.map(vehicles, &vehicle/1)}
      {:ok, %Vehicle{} = vehicle} -> %{ok: vehicle(vehicle)}
      {:error, %TeslaApi.Error{reason: reason, message: message}} -> error(reason, message)
    end
  end

  defp error(reason, message) when is_binary(message) or is_integer(message),
    do: %{error: reason, message: message}

  # What the HTTP client gives as the reason instead of a text.
  defp error(reason, _none), do: %{error: reason}

  defp vehicle(%Vehicle{} = vehicle) do
    vehicle
    |> Map.take(~w(id vehicle_id vin state display_name)a)
    |> Map.put(:states, for(state <- @states, Map.fetch!(vehicle, state), do: state))
  end
end
