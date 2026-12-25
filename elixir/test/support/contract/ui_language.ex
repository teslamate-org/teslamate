defmodule TeslaMate.Contract.UiLanguage do
  @moduledoc """
  The language a page is shown in.

  `given`, all optional: `query`, the `locale` in the URL; `session`, the
  language of the visitor's session; `accept_language`, the header of the
  browser. The result is the language tag of the page.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised!: 1]
  import Phoenix.ConnTest
  import Plug.Conn, only: [put_req_header: 3]

  alias TeslaMate.Contract
  alias TeslaMateWeb.Plugs.Locale

  @endpoint TeslaMateWeb.Endpoint

  @impl true
  def run(given) do
    [query, session, accept] = Contract.take!(given, [], ["query", "session", "accept_language"])
    start_supervised!(@endpoint)

    conn =
      init_test_session(
        build_conn(),
        if(session, do: %{Locale.session_key() => session}, else: %{})
      )

    conn = if accept, do: put_req_header(conn, "accept-language", accept), else: conn

    get(conn, "/sign_in", if(query, do: %{"locale" => query}, else: %{})).assigns.html_lang
  end
end
