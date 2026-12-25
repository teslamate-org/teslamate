defmodule TeslaMate.Contract.StreamConnection do
  @moduledoc """
  Where the stream of a car connects to.

  `given`: `token`, the access token, null without one. The result is the `url`
  and whether the certificate of the server is verified (`verify`), or
  `{"error": "not_signed_in"}`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock

  alias TeslaMate.{Api, Auth, Contract}

  @impl true
  def run(given) do
    [token] = Contract.take!(given, ["token"])

    # The session renews its tokens on start otherwise, see api_session.
    Application.put_env(:teslamate, :disable_token_refresh, true)
    on_exit(fn -> Application.delete_env(:teslamate, :disable_token_refresh) end)
    start_supervised!(TeslaMate.Vault)
    if token, do: :ok = Auth.save(%{token: token, refresh_token: "refresh-1"})
    start_supervised!({Api, name: __MODULE__})

    connect = fn url, _module, _state, opts -> {:ok, %{url: url, verify: not opts[:insecure]}} end

    with_mocks [{WebSockex, [:passthrough], start_link: connect}] do
      case Api.stream(__MODULE__, 2001, fn _event -> :ok end) do
        {:ok, connection} -> connection
        {:error, reason} -> %{error: reason}
      end
    end
  end
end
