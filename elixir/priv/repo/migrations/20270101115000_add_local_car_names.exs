defmodule TeslaMate.Repo.Migrations.AddLocalCarNames do
  use Ecto.Migration

  def change do
    alter table(:car_settings) do
      add :use_local_name, :boolean, null: false, default: false
      add :local_name, :text
    end
  end
end
