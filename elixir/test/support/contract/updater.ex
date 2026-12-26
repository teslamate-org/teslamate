defmodule TeslaMate.Contract.Updater do
  @moduledoc """
  Whether a newer TeslaMate is out, from GitHub's latest release.

  `given`: `version`, the running one. The result is the newer version or null.
  With `asked`, the page asks for it at another moment than after a check:

    * `from_the_start` — the result says after how many minutes the first check
      runs and every how many hours the next ones do, and what the page gets
      before (`at_first`) and after each of two checks (`after_checks`)
    * `during_a_check` — the page gets its answer while a check is running
    * `while_down` — the process that checks is not running
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Updater}
  alias TeslaMate.Contract.Timers

  @impl true
  def run(given) do
    [version, asked] = Contract.take!(given, ["version"], ["asked"])
    asked(asked, version)
  end

  defp asked(nil, version) do
    # check_after: 0 checks before the updater answers its first call.
    start_supervised!({Updater, name: __MODULE__, version: version, check_after: 0})
    update()
  end

  defp asked("from_the_start", version) do
    {updater, timers} =
      Timers.set_by(fn -> start_supervised!({Updater, name: __MODULE__, version: version}) end)

    {[next], [first]} = Enum.split_with(timers, & &1[:repeats])
    at_first = update()

    %{
      first_check_after_min: first.ms / 60_000,
      then_every_h: next.ms / 3_600_000,
      at_first: at_first,
      after_checks:
        for %{message: message} <- [first, next] do
          send(updater, message)
          update()
        end
    }
  end

  defp asked("during_a_check", version) do
    updater = start_supervised!({Updater, name: __MODULE__, version: version})
    :sys.suspend(updater)
    Updater.get_update(__MODULE__)
  end

  defp asked("while_down", _version), do: Updater.get_update(__MODULE__)

  defp update do
    # The call's own timeout of 50 ms is meant for a page, not for a test.
    :sys.get_state(__MODULE__)
    Updater.get_update(__MODULE__)
  end
end
