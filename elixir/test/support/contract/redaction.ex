defmodule TeslaMate.Contract.Redaction do
  @moduledoc """
  Credentials stay out of the logs.

  `given` is one of

    * `url` — the URL of a request; the result is what is logged of it
    * `answer`, an answer of Tesla that is an error: its `status`, and the
      `url`, `query` and `headers` of the request; the result lists which of
      the `secrets` show up in what is logged of the error
  """
  @behaviour TeslaMate.Contract

  alias TeslaApi.Error
  alias TeslaMate.Contract

  @impl true
  def run(given) do
    case Contract.take!(given, [], ["url", "answer", "secrets"]) do
      [url, nil, nil] ->
        Error.redact_url(url)

      [nil, answer, secrets] ->
        env = %Tesla.Env{
          url: answer["url"],
          status: answer["status"],
          body: answer["body"],
          query: Enum.to_list(answer["query"]),
          headers: Enum.to_list(answer["headers"]),
          opts: Enum.to_list(answer["options"])
        }

        {:error, error} = Error.into({:ok, env}, :unknown)
        logged = inspect(error, limit: :infinity, printable_limit: :infinity)
        Enum.filter(secrets, &String.contains?(logged, &1))
    end
  end
end
