defmodule TeslaMate.Repo.Migrations.AddUsableKwhNewToCarSettings do
  use Ecto.Migration

  def change do
    alter table(:car_settings) do
      add :usable_kwh_new, :decimal, precision: 5, scale: 2
    end

    create constraint(:car_settings, :positive_usable_kwh_new, check: "usable_kwh_new > 0")
  end
end
