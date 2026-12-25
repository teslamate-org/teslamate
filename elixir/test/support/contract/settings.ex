defmodule TeslaMate.Contract.Settings do
  @moduledoc """
  The settings page: what is accepted, how it is stored and what follows.

  `given`: `global`, the changed global settings, or `car`, the changed
  settings of the car with the label `car_id`. Another `language` fetches the
  stored addresses again, from the `responses`. The result is `"ok"` or
  `{"error": ...}`: the messages by field, or why the addresses could not be
  fetched.
  """
  @behaviour TeslaMate.Contract

  import Mock

  alias TeslaMate.{Contract, Log, Settings}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Locations.Geocoder

  # The tests are compiled with a stand-in for the geocoder; here it passes on
  # to the real one, whose requests the harness answers.
  @geocoder [
    details: &Geocoder.details/2,
    reverse_lookup: &Geocoder.reverse_lookup/3
  ]

  @impl true
  def run(given) do
    with_mocks([{GeocoderMock, [:passthrough], @geocoder}], do: update(given))
  end

  defp update(given) do
    case Contract.take!(given, [], ["global", "car"]) do
      [%{} = attrs, nil] ->
        Settings.get_global_settings!() |> Settings.update_global_settings(attrs)

      [nil, %{"car_id" => id} = attrs] ->
        id
        |> Database.id!()
        |> Log.get_car!()
        |> Settings.get_car_settings!()
        |> Settings.update_car_settings(Map.delete(attrs, "car_id"))
    end
    |> case do
      {:ok, _settings} -> "ok"
      {:error, %Ecto.Changeset{} = changeset} -> %{error: Contract.errors(changeset)}
      {:error, reason} -> %{error: reason}
    end
  end
end
