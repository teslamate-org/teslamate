defmodule TeslaMate.Contract.Http do
  @moduledoc """
  The remote servers of a contract case.

  Stands in for the HTTP adapter of every client (`Tesla.Adapter.Finch`), the
  last step before the network. So what a case sees is what would go over the
  wire, after every middleware, and an answer takes the same way back.

  A response is `{"status": 200, "headers": {...}, "body": ...}` or, when the
  request fails before one arrives, `{"error": "timeout"}`. Instead of a code,
  the error can be `{"tls_alert": "unknown_ca"}` or `{"in_words": "..."}`, what
  the HTTP client says about its own failure. `{"crash": true}` is a request that
  takes its caller down instead of returning. A body that is a
  JSON object or list is sent as JSON with its content type; a string is sent
  as it is, with the headers given.

  A request is `{"method": ..., "url": ..., "headers": {...}, "body": ...}`:
  the URL with its query, the header names in lower case, the body decoded if
  it is JSON and absent if there is none. TeslaMate's version in the user
  agent, which every release changes, is `$teslamate_version`.
  """

  import Mock

  @doc """
  Runs `fun` while the requests of all processes get `responses` one after
  the other. Returns its result and the requests.
  """
  def answer(responses, fun) do
    {:ok, server} = Agent.start_link(fn -> {responses, []} end, name: __MODULE__)

    try do
      with_mocks [
        {Tesla.Adapter.Finch, [], call: fn env, _opts -> respond(server, env) end}
      ] do
        result = fun.()
        {left, requests} = Agent.get(server, & &1)

        if left != [] do
          raise "#{length(left)} of the responses were not asked for: #{inspect(left)}"
        end

        {result, Enum.reverse(requests)}
      end
    after
      Agent.stop(server)
    end
  end

  @doc "Runs `fun` while no request is answered: the servers take their time."
  def while_unanswered(fun) do
    :sys.suspend(__MODULE__)
    fun.()
  after
    :sys.resume(__MODULE__)
  end

  @doc "How long the clients wait for each server, by the requests made so far."
  def waits do
    for {_pid, {Tesla.Adapter.Finch, :call, [env, opts]}, _response} <-
          :meck.history(Tesla.Adapter.Finch),
        uri = URI.parse(env.url),
        into: %{} do
      {"#{uri.scheme}://#{uri.host}",
       %{connection_ms: opts[:pool_timeout], answer_ms: opts[:receive_timeout]}}
    end
  end

  # The HTTP client asks the module of an error for its text.
  @doc false
  def format_error(words), do: words

  defp respond(server, %Tesla.Env{} = env) do
    request = request(env)

    server
    |> Agent.get_and_update(
      fn
        {[response | left], requests} -> {response, {left, [request | requests]}}
        {[], requests} -> {nil, {[], [request | requests]}}
      end,
      :infinity
    )
    |> case do
      nil -> raise "no response left for the request #{inspect(request)}"
      %{"error" => reason} -> {:error, failure(reason)}
      %{"crash" => true} -> raise "the request crashed"
      response -> {:ok, response(env, response)}
    end
  end

  defp failure(%{"tls_alert" => alert}), do: {:tls_alert, String.to_atom(alert)}
  defp failure(%{"in_words" => words}), do: %Mint.HTTPError{reason: words, module: __MODULE__}
  defp failure(reason), do: String.to_atom(reason)

  defp response(%Tesla.Env{} = env, %{"status" => status} = response) do
    headers = response |> Map.get("headers", %{}) |> Enum.to_list()

    {headers, body} =
      case Map.get(response, "body", "") do
        body when is_binary(body) -> {headers, body}
        json -> {[{"content-type", "application/json"} | headers], Jason.encode!(json)}
      end

    %Tesla.Env{env | status: status, headers: headers, body: body}
  end

  defp request(%Tesla.Env{} = env) do
    request = %{
      "method" => env.method |> to_string() |> String.upcase(),
      "url" => Tesla.build_url(env),
      "headers" => Map.new(env.headers, fn {k, v} -> {String.downcase(k), mask_version(v)} end)
    }

    case env.body do
      nil -> request
      body -> Map.put(request, "body", decode(IO.iodata_to_binary(body)))
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _reason} -> body
    end
  end

  defp mask_version(value),
    do: String.replace(value, TeslaMate.Version.version(), "$teslamate_version")
end
