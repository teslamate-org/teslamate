defmodule TeslaMate.Contract.TokenRefresh do
  @moduledoc """
  Exchanging the refresh token for new tokens.

  `given`: `access` and `refresh`, the current tokens. The access token names
  the server that issued it, which is where the refresh goes.

  The result is `{"ok": {"access", "refresh", "expires_in"}}` or `{"error":
  <reason>, "message": <text>}`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.{Auth, Error}
  alias TeslaMate.Contract

  @impl true
  def run(given) do
    [access, refresh] = Contract.take!(given, ["access", "refresh"])

    case Auth.refresh(%Auth{token: access, refresh_token: refresh}) do
      {:ok, %Auth{} = auth} ->
        %{ok: %{access: auth.token, refresh: auth.refresh_token, expires_in: auth.expires_in}}

      {:error, %Error{reason: reason, message: message}} ->
        %{error: reason, message: message}
    end
  end
end
