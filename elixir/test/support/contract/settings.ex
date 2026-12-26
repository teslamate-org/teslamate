defmodule TeslaMate.Contract.Settings do
  @moduledoc """
  The settings page: what is accepted, how it is stored and what follows.

  `given`: `global`, the changed global settings, or `car`, the changed
  settings of the car with the label `car_id`. Another `language` fetches the
  stored addresses again, from the `responses`. The result is `"ok"` or
  `{"error": ...}`: the messages by field, or why the addresses could not be
  fetched; or `{"refused": <message>}` if there is no single row of settings.
  With `languages`, codes, the result is the list of those that are accepted. With
  `known_addresses`, a number, it is how many of them each request asks for when
  the language changes.
  """
  @behaviour TeslaMate.Contract

  import Mock

  alias TeslaMate.{Contract, Locations, Log, Repo, Settings}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Locations.Geocoder
  alias TeslaMate.Settings.GlobalSettings

  # The tests are compiled with a stand-in for the geocoder; here it passes on
  # to the real one, whose requests the harness answers.
  @geocoder [
    details: &Geocoder.details/2,
    reverse_lookup: &Geocoder.reverse_lookup/3
  ]

  @impl true
  def run(given) do
    case Contract.take!(given, [], ["known_addresses", "global", "car", "languages"]) do
      [count, nil, nil, nil] when is_integer(count) -> requests_for(count)
      _update -> with_mocks([{GeocoderMock, [:passthrough], @geocoder}], do: update(given))
    end
  rescue
    error in RuntimeError -> %{refused: error.message}
  end

  defp requests_for(count) do
    for id <- 1..count do
      place = %{osm_id: id, osm_type: "way", display_name: "#{id}", raw: %{}}
      {:ok, _address} = Locations.create_address(Map.merge(place, %{latitude: 1, longitude: 2}))
    end

    test = self()

    details = fn addresses, "de" ->
      send(test, {:asked_for, length(addresses)})
      {:ok, Enum.map(addresses, &Map.from_struct/1)}
    end

    with_mock GeocoderMock, [:passthrough], details: details do
      {:ok, _localized} = Locations.fetch_localized_addresses("de")
    end

    Repo.delete_all(Locations.Address)
    asked_for()
  end

  defp asked_for do
    receive do
      {:asked_for, count} -> [count | asked_for()]
    after
      0 -> []
    end
  end

  defp update(given) do
    case Contract.take!(given, [], ["global", "car", "languages"]) do
      [nil, nil, codes] when is_list(codes) ->
        settings = Settings.get_global_settings!()
        {:ok, Enum.filter(codes, &GlobalSettings.changeset(settings, %{language: &1}).valid?)}

      [%{} = attrs, nil, nil] ->
        Settings.get_global_settings!() |> Settings.update_global_settings(attrs)

      [nil, %{"car_id" => id} = attrs, nil] ->
        id
        |> Database.id!()
        |> Log.get_car!()
        |> Settings.get_car_settings!()
        |> Settings.update_car_settings(Map.delete(attrs, "car_id"))
    end
    |> case do
      {:ok, languages} when is_list(languages) -> languages
      {:ok, _settings} -> "ok"
      {:error, %Ecto.Changeset{} = changeset} -> %{error: Contract.errors(changeset)}
      {:error, reason} -> %{error: reason}
    end
  end
end
