defmodule TeslaMate.Contract.Web do
  @moduledoc """
  The HTTP endpoints that serve something other than a page.

  `given`: `method` and `path`; a label in the path stands for its id.
  `vehicle` puts a logger in place of the car's: it answers `suspend_logging`
  or `resume_logging` with `ok` or the reason it refuses, `{"too_many_request":
  <seconds>}` for Tesla's rate limit. `signed_in` and `importing` say whether
  there are tokens and files to import.

  The result is the `status`, the `headers` that carry meaning for the client
  and the `body`: decoded if it is JSON, `{"file": <name>}` if it is this file of
  the repository, otherwise its lines, without indentation and empty ones, which
  XML does not distinguish.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Phoenix.ConnTest

  alias TeslaMate.Contract
  alias TeslaMate.Contract.Database

  defmodule Logger do
    @moduledoc "Answers for the vehicle process, under its name."
    use GenServer

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts[:replies], name: opts[:name])

    @impl true
    def init(replies), do: {:ok, replies}

    @impl true
    def handle_call(request, _from, replies),
      do: {:reply, Map.fetch!(replies, to_string(request)), replies}
  end

  @endpoint TeslaMateWeb.Endpoint
  @headers ~w(content-type content-disposition location)

  @impl true
  def run(given) do
    [method, path, vehicle, signed_in?, importing?] =
      Contract.take!(given, ["method", "path"], ["vehicle", "signed_in", "importing"])

    start_supervised!(@endpoint)
    if importing?, do: import_mode()
    if vehicle, do: start_logger(vehicle)

    path = Regex.replace(~r{\w+_\d+(?=/|$)}, path, &(&1 |> Database.id!() |> to_string()))

    # The tests are compiled without the lookup of the tokens.
    conn = Plug.Conn.assign(build_conn(), :signed_in?, signed_in? || false)
    conn = answer(conn, method |> String.downcase() |> String.to_atom(), path)

    %{
      status: conn.status,
      headers:
        for({name, value} <- conn.resp_headers, name in @headers, into: %{}, do: {name, value}),
      body: body(conn.resp_body)
    }
  end

  # An error is raised here again after the client got its answer.
  defp answer(conn, method, path) do
    dispatch(conn, @endpoint, method, path)
  catch
    _kind, _reason ->
      receive do
        {_ref, {status, headers, body}} ->
          %{status: status, resp_headers: headers, resp_body: body}
      after
        0 -> raise "no answer to the client"
      end
  end

  defp import_mode do
    Application.put_env(:teslamate, :import_directory, "import")
    on_exit(fn -> Application.delete_env(:teslamate, :import_directory) end)
  end

  defp start_logger(%{"car" => car} = vehicle) do
    replies =
      vehicle |> Map.delete("car") |> Map.new(fn {call, reply} -> {call, reply(reply)} end)

    start_supervised!({__MODULE__.Logger, name: :"#{Database.id!(car)}", replies: replies})
  end

  defp reply("ok"), do: :ok
  defp reply(%{"too_many_request" => seconds}), do: {:error, {:too_many_request, seconds}}
  # Not to_existing_atom: the module that knows the reason may not be loaded yet.
  defp reply(reason), do: {:error, String.to_atom(reason)}

  @files Map.new(~w(LICENSE NOTICE), fn name ->
           {File.read!(Path.expand("../../../../#{name}", __DIR__)), name}
         end)

  defp body(body) when is_map_key(@files, body), do: %{file: @files[body]}

  defp body(body) do
    case Jason.decode(body) do
      {:ok, json} ->
        json

      {:error, _reason} ->
        body |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end
  end
end
