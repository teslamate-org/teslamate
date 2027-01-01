defmodule TeslaMate.Settings.CarSettings do
  use Ecto.Schema
  import Ecto.Changeset

  alias TeslaMate.Log.Car

  @type t :: %__MODULE__{}

  schema "car_settings" do
    field :suspend_min, :integer, default: 21
    field :suspend_after_idle_min, :integer, default: 15
    field :req_not_unlocked, :boolean, default: false
    field :free_supercharging, :boolean, default: false
    field :use_streaming_api, :boolean, default: true
    field :enabled, :boolean, default: true
    field :use_local_name, :boolean, default: false
    field :local_name, :string
    field :lfp_battery, :boolean, default: false
    field :usable_kwh_new, :decimal

    has_one :car, Car, foreign_key: :settings_id
  end

  @all_fields [
    :suspend_min,
    :suspend_after_idle_min,
    :req_not_unlocked,
    :free_supercharging,
    :use_streaming_api,
    :enabled,
    :use_local_name,
    :lfp_battery
  ]

  @optional_fields [:usable_kwh_new]

  def local_name_changeset(settings, attrs) do
    settings
    |> cast(attrs, [:local_name])
    |> update_change(:local_name, fn name -> name && String.trim(name) end)
    |> validate_length(:local_name, max: 40)
    |> validate_format(:local_name, ~r/^[^\p{Cc}]*$/u)
  end

  @doc false
  def changeset(units, attrs) do
    units
    |> cast(attrs, @all_fields ++ @optional_fields)
    |> validate_required(@all_fields)
    # Rounded to the two places the column stores, so the validation checks the stored value
    |> update_change(:usable_kwh_new, fn
      nil -> nil
      kwh -> Decimal.round(kwh, 2)
    end)
    |> validate_number(:usable_kwh_new, greater_than: 0, less_than: 1000)
    |> check_constraint(:usable_kwh_new,
      name: :positive_usable_kwh_new,
      message: "must be greater than 0"
    )
  end
end
