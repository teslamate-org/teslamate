defmodule TeslaMateWeb.CarTitle do
  @moduledoc """
  User-facing title of a car, shared by every page that names one: cars
  without a name are titled by their full VIN.
  """
  use Gettext, backend: TeslaMateWeb.Gettext

  alias TeslaMate.Log.Car
  alias TeslaMate.Settings.CarSettings

  def display_name(%CarSettings{use_local_name: true, local_name: name}, fallback),
    do: name || fallback

  def display_name(_, fallback), do: fallback

  @doc """
  Returns the title and the VIN label shown next to it. A car without a name
  shows its full VIN as title and label; a named car is labeled by the last six
  characters of its VIN.
  """
  @spec format(String.t() | nil, String.t()) :: {String.t(), String.t()}
  def format(name, vin) when name in [nil, ""] do
    label = gettext("VIN %{vin}", vin: vin)
    {label, label}
  end

  def format(name, vin) do
    {name, gettext("VIN %{vin}", vin: String.slice(vin, -6, 6))}
  end

  @doc "Returns the local title when enabled, otherwise the Tesla name or VIN."
  @spec title(Car.t() | CarSettings.t()) :: String.t()
  def title(%CarSettings{car: car} = settings), do: title(%{car | settings: settings})

  def title(%Car{name: name, vin: vin, settings: settings}) do
    {title, _vin_label} = format(display_name(settings, name), vin)
    title
  end
end
