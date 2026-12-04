defmodule TeslaMate.Repo.Migrations.IndexGeofenceEndpoints do
  use Ecto.Migration

  # Commit the backfill before building the index and run VACUUM outside a transaction.
  @disable_ddl_transaction true

  def up do
    execute """
    WITH endpoints(id) AS (
      SELECT start_position_id FROM public.drives
      UNION SELECT end_position_id FROM public.drives
      UNION SELECT position_id FROM public.charging_processes
    )
    UPDATE public.positions p SET is_endpoint = true
    FROM endpoints e WHERE p.id = e.id AND p.is_endpoint IS NOT TRUE
    """

    create_if_not_exists(
      index(:positions, [:id],
        name: :positions_endpoint_coordinates_index,
        include: [:latitude, :longitude],
        where: "is_endpoint"
      )
    )

    execute "VACUUM public.positions"
  end

  # The matching index may have been created by the operator.
  def down, do: :ok
end
