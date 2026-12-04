defmodule TeslaMate.Repo.Migrations.MarkGeofenceEndpoints do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE public.positions ADD COLUMN IF NOT EXISTS is_endpoint boolean NULL
    """

    execute """
    CREATE OR REPLACE FUNCTION public.teslamate_mark_position_endpoints() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
    DECLARE
      position_ids integer[];
      endpoint_id integer;
    BEGIN
      IF TG_TABLE_NAME = 'drives' THEN
        position_ids := ARRAY[NEW.start_position_id, NEW.end_position_id];
      ELSE
        position_ids := ARRAY[NEW.position_id];
      END IF;

      -- A previous endpoint can still be referenced elsewhere. The geofence
      -- update joins against current references, so old marks are harmless.
      FOR endpoint_id IN
        SELECT DISTINCT id FROM unnest(position_ids) AS ids(id) WHERE id IS NOT NULL ORDER BY id
      LOOP
        UPDATE public.positions SET is_endpoint = true
        WHERE id = endpoint_id AND is_endpoint IS NOT TRUE;
      END LOOP;
      RETURN NULL;
    END;
    $$
    """

    execute """
    CREATE OR REPLACE TRIGGER teslamate_mark_drive_endpoints
    AFTER INSERT OR UPDATE OF start_position_id, end_position_id ON public.drives
    FOR EACH ROW EXECUTE FUNCTION public.teslamate_mark_position_endpoints()
    """

    execute """
    CREATE OR REPLACE TRIGGER teslamate_mark_charging_endpoints
    AFTER INSERT OR UPDATE OF position_id ON public.charging_processes
    FOR EACH ROW EXECUTE FUNCTION public.teslamate_mark_position_endpoints()
    """
  end

  # Older queries ignore this column. Keep it and its maintenance triggers on
  # downgrade because a pre-existing installation may be using them.
  def down, do: :ok
end
