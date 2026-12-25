defmodule TeslaMate.Contract.DriveClosing do
  @moduledoc """
  Closing a drive: aggregating its positions, or deleting it.

  `given`: `drive`, a label. The result is `"closed"` or `"deleted"`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, Log, Repo}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Log.Drive

  @impl true
  def run(given) do
    [id] = Contract.take!(given, ["drive"])

    case Drive |> Repo.get!(Database.id!(id)) |> Log.close_drive() do
      {:ok, %Drive{__meta__: %{state: :deleted}}} -> "deleted"
      {:ok, %Drive{}} -> "closed"
    end
  end
end
