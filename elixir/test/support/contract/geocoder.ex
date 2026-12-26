defmodule TeslaMate.Contract.Geocoder do
  @moduledoc """
  Nominatim: the requests for addresses and the address read from an answer.

  `given`: either `reverse`, the coordinates to look up, or `details`, the
  addresses to fetch again by their `osm_id` and `osm_type`; `language`.

  The result is `{"ok": <address>}`, for `details` a list of them, or
  `{"error": ...}`. The address leaves out `raw`, the answer itself, and
  fields without a value.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.Contract
  alias TeslaMate.Locations.{Address, Geocoder}

  @impl true
  def run(given) do
    [language, reverse, details] = Contract.take!(given, ["language"], ["reverse", "details"])

    case {reverse, details} do
      {%{"latitude" => lat, "longitude" => lng}, nil} ->
        Geocoder.reverse_lookup(lat, lng, language)

      {nil, details} ->
        details
        |> Enum.map(&%Address{osm_id: &1["osm_id"], osm_type: &1["osm_type"]})
        |> Geocoder.details(language)
    end
    |> case do
      {:ok, addresses} when is_list(addresses) ->
        %{ok: Enum.map(addresses, &address/1)}

      {:ok, address} ->
        %{ok: address(address)}

      {:error, {:geocoding_failed, reason}} ->
        %{error: %{geocoding_failed: reason}}

      {:error, [reason: reason, env: %Tesla.Env{status: status}]} ->
        %{error: reason, status: status}

      {:error, {Tesla.Middleware.JSON, :decode, _}} ->
        %{error: "invalid JSON"}

      {:error, reason} ->
        %{error: reason}
    end
  end

  defp address(attrs) do
    true = is_map(attrs.raw)

    # As stored: an empty text is no value.
    attrs |> Map.delete(:raw) |> Map.reject(fn {_field, value} -> value in [nil, ""] end)
  end
end
