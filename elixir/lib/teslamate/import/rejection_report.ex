defmodule TeslaMate.Import.RejectionReport do
  @moduledoc false

  alias TeslaMate.Import.RejectedRow

  @max_examples 100

  # `date_limit_row` is the row at which the import stopped because TeslaMate
  # already has data from that date on. It is no rejected row: the rows
  # counted here were skipped while the import continued, that row ends it.
  # So it does not count and is not subject to the example limit.
  defstruct count: 0, examples: [], date_limit_row: nil

  def max_examples, do: @max_examples

  def record(%__MODULE__{} = report, %RejectedRow{} = rejected_row) do
    examples =
      if length(report.examples) < @max_examples do
        report.examples ++ [rejected_row]
      else
        report.examples
      end

    %__MODULE__{report | count: report.count + 1, examples: examples}
  end

  def put_date_limit_row(
        %__MODULE__{} = report,
        %RejectedRow{reason: :date_limit_reached} = rejected_row
      ) do
    %__MODULE__{report | date_limit_row: rejected_row}
  end

  def truncated?(%__MODULE__{count: count, examples: examples}), do: count > length(examples)
end
