defmodule TeslaMate.Repo.Migrations.RecalcChargeEnergyUsedPhaseSwitching do
  use Ecto.Migration

  # Phases used to be determined once per charging process. When the charger
  # switches between single and three phases during a process, one phase count
  # was applied to every row and charge_energy_used was over- or understated.
  # Recompute the stored value for processes with more than one reported phase
  # count, determining phases per reported count as the application now does.
  # Only rows whose value actually changes are written, an existing value is
  # never overwritten with NULL, and cost is left untouched since it may have
  # been edited manually.
  def up do
    execute("""
    WITH switching AS (
      SELECT charging_process_id AS cp_id
      FROM charges
      WHERE charger_phases IS NOT NULL
      GROUP BY 1
      HAVING count(DISTINCT charger_phases) > 1
    ), detection AS (
      SELECT c.charging_process_id AS cp_id,
             c.charger_phases AS reported,
             avg(c.charger_power * 1000.0 / nullif(c.charger_actual_current::int * c.charger_voltage, 0)) AS p,
             avg(c.charger_phases)::int AS r,
             count(*) AS n
      FROM charges c
      JOIN switching s ON s.cp_id = c.charging_process_id
      WHERE c.charger_phases IS NOT NULL
      GROUP BY 1, 2
    ), phases AS (
      SELECT cp_id,
             reported,
             CASE WHEN p IS NOT NULL AND p > 0 AND n > 15 THEN
               CASE WHEN r = round(p) THEN r::float
                    WHEN r = 3 AND abs(p / sqrt(3.0) - 1) <= 0.1 THEN sqrt(3.0)
                    WHEN round(p) > 0 AND abs(round(p) - p) <= 0.3 THEN round(p)::float
               END
             END AS ph
      FROM detection
    ), integrated AS (
      SELECT c.charging_process_id AS cp_id,
             CASE WHEN c.charger_phases IS NULL THEN c.charger_power::float
                  ELSE coalesce(c.charger_actual_current::int * c.charger_voltage * ph.ph / 1000.0, c.charger_power)
             END *
             EXTRACT(epoch FROM (c.date - lag(c.date) OVER (PARTITION BY c.charging_process_id ORDER BY c.date))) / 3600 AS energy
      FROM charges c
      JOIN switching s ON s.cp_id = c.charging_process_id
      LEFT JOIN phases ph ON ph.cp_id = c.charging_process_id AND ph.reported = c.charger_phases
    ), recomputed AS (
      SELECT cp_id,
             round(sum(energy) FILTER (WHERE energy >= 0)::numeric, 2) AS used
      FROM integrated
      GROUP BY 1
    )
    UPDATE charging_processes cp
    SET charge_energy_used = r.used
    FROM recomputed r
    WHERE cp.id = r.cp_id
      AND r.used IS NOT NULL
      AND cp.charge_energy_used IS DISTINCT FROM r.used
    """)
  end

  def down do
    # The pre-migration values are not preserved.
    :ok
  end
end
