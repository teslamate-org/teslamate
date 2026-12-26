defmodule TeslaMate.Contract.HttpConnections do
  @moduledoc """
  The HTTP connections TeslaMate keeps, by server.

  `given`: `{}`; the environment decides. The result lists for each server the
  number of connections (null: as many as the HTTP client sees fit), the
  `proxy` they go through and the TLS versions they are limited to; `other`
  stands for every other server. TeslaMate does not start with an address it
  cannot use: `{"error": <message>}`.
  """
  @behaviour TeslaMate.Contract

  alias TeslaMate.{Contract, HTTP}

  @impl true
  def run(given) do
    [] = Contract.take!(given, [])

    Map.new(HTTP.pools(), fn {server, pool} ->
      {if(server == :default, do: "other", else: server),
       %{
         connections: pool[:size],
         proxy: proxy(pool[:conn_opts][:proxy]),
         tls: pool[:conn_opts][:transport_opts][:versions]
       }}
    end)
  rescue
    error in ArgumentError -> %{error: error.message}
  end

  defp proxy(nil), do: nil
  defp proxy({scheme, host, port, []}), do: "#{scheme}://#{host}:#{port}"
end
