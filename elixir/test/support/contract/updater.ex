defmodule TeslaMate.Contract.Updater do
  @moduledoc """
  Whether a newer TeslaMate is out, from GitHub's latest release.

  `given`: `version`, the running one. The result is the newer version or null.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]

  alias TeslaMate.{Contract, Updater}

  @impl true
  def run(given) do
    [version] = Contract.take!(given, ["version"])
    # check_after: 0 checks before the updater answers its first call.
    start_supervised!({Updater, name: __MODULE__, version: version, check_after: 0})
    # The call's own timeout of 50 ms is meant for a page, not for a test.
    :sys.get_state(__MODULE__)
    Updater.get_update(__MODULE__)
  end
end
