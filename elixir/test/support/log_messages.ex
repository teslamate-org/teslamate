defmodule TeslaMate.LogMessages do
  @moduledoc """
  What TeslaMate logs while a function runs, as `"[level] message"` in the order
  of the calls: the wording is part of what the characterization scenarios and
  the contracts pin.

  The code under `lib/` counts, on every level down to debug, and the line that
  every HTTP request leaves (`Tesla.Middleware.Logger`), whose level TeslaMate
  decides; its duration is `$n`. The log of the test support, of the other
  libraries and of OTP is left out.

  ## Named values

  A message can hold a value as Elixir prints it (`inspect/1`), or what a
  library says. That is not TeslaMate's wording, and it changes with every
  field of a struct. Such a value is named instead: a struct is
  `$TeslaApi.Vehicle`, a map `$map`, a process, a reference or a changeset
  `$PID`, `$Reference`, `$Ecto.Changeset`, a stacktrace `$stacktrace`, the
  database driver's complaint about a value `$database_error` and what the
  WebSocket client says about a failure `$connection_error`. Atoms, numbers,
  texts and the tuples and lists around such values stay.

  ## Repetition

  A replay repeats its last event as long as it takes (`Characterization`),
  and with it what is logged. `mark/2` starts the next section, named by the
  event: within all sections of one event, a message counts once.
  """

  @doc """
  Runs `fun`, which gets the capture for `mark/2`. Returns its result and the
  messages.
  """
  def capture(fun) when is_function(fun, 1) do
    table = :ets.new(__MODULE__, [:ordered_set, :public])
    Process.put(__MODULE__, table)
    handler = :"#{__MODULE__}_#{System.unique_integer([:positive])}"

    :ok = :logger.add_handler(handler, __MODULE__, %{level: :all, config: table})
    :ok = Logger.put_application_level(:teslamate, :debug)
    :ok = Logger.put_module_level(Tesla.Middleware.Logger, :debug)

    try do
      result = fun.(table)
      {result, messages(table)}
    after
      :ok = Logger.delete_module_level(Tesla.Middleware.Logger)
      :ok = Logger.delete_application_level(:teslamate)
      :ok = :logger.remove_handler(handler)
      :ets.delete(table)
    end
  end

  @doc "Adds messages another TeslaMate has logged, captured there, to the capture of the caller."
  def add(messages) do
    table = Process.get(__MODULE__)
    for message <- messages, do: insert(table, {:message, message})
    :ok
  end

  @doc "Starts the section of the event `name`."
  def mark(table, name), do: insert(table, {:mark, name})

  # The callback of a logger handler, which runs in the process that logs.
  @doc false
  def log(%{level: level, msg: {:string, message}, meta: meta}, %{config: table}) do
    message = IO.chardata_to_string(message)

    if of_teslamate?(meta, message) do
      insert(
        table,
        {:message, "[#{level}] " <> (message |> String.trim_trailing() |> name())}
      )
    end
  end

  def log(_event, _config), do: :ok

  # With `debug: true`, the HTTP client also dumps the request and its answer.
  defp of_teslamate?(%{mfa: {Tesla.Middleware.Logger, _fun, _arity}}, message),
    do: not String.starts_with?(message, "\n>>> REQUEST >>>")

  # Plug's own message has the file of the module it is used in.
  defp of_teslamate?(%{mfa: {module, _fun, _arity}, file: file}, message) do
    Application.get_application(module) == :teslamate and
      file |> to_string() |> String.starts_with?("lib/") and
      not (message =~ ~r/ halted in \S+\/2$/)
  end

  defp of_teslamate?(_meta, _message), do: false

  defp insert(table, entry), do: :ets.insert(table, {System.unique_integer([:monotonic]), entry})

  defp messages(table) do
    {messages, _event} =
      table
      |> :ets.tab2list()
      |> Enum.flat_map_reduce(nil, fn
        {_key, {:mark, event}}, _event -> {[], event}
        {key, {:message, message}}, event -> {[{event || key, message}], event}
      end)

    messages |> Enum.uniq() |> Enum.map(fn {_event, message} -> message end)
  end

  @doc "The message with its values named, see the moduledoc."
  def name(message) do
    message
    |> String.replace(~r/\(\d+\.\d+ ms\)$/, "($n ms)")
    |> String.replace(~r/Postgrex expected .*/s, "$database_error")
    |> String.replace(~r/^(Disconnected! ).*( \| \d+)$/s, "\\1$connection_error\\2")
    |> String.replace(~r/\n +\([\w.]+ [\w.-]+\) \S+:\d+: .*/s, "\n$stacktrace")
    |> name_values("")
  end

  @struct ~r/\A%([A-Z][\w.]*)?(\{)/
  @opaque_value ~r/\A#([A-Z][\w.]*)(<)/
  @stacktrace ~r/\A(\[)\s*\{[A-Z:][\w.]*,\s+:[^,]+,\s+\d+,\s+\[/

  defp name_values("", acc), do: acc

  defp name_values(message, acc) do
    with {name, bracket} <- begins(message),
         {:ok, rest} <- message |> after_first(bracket) |> skip(bracket, 1) do
      name_values(rest, acc <> "$" <> name)
    else
      nil ->
        {char, rest} = String.split_at(message, 1)
        name_values(rest, acc <> char)
    end
  end

  defp begins(message) do
    cond do
      match = Regex.run(@struct, message) ->
        [_all, struct, bracket] = match
        {if(struct == "", do: "map", else: struct), bracket}

      match = Regex.run(@opaque_value, message) ->
        [_all, name, bracket] = match
        {name, bracket}

      Regex.match?(@stacktrace, message) ->
        {"stacktrace", "["}

      true ->
        nil
    end
  end

  defp after_first(message, bracket),
    do: message |> String.split(bracket, parts: 2) |> List.last()

  @closing %{"{" => "}", "<" => ">", "[" => "]"}

  # What follows the value once its brackets are closed, those in a text not
  # counted. nil if they are not: the message only looks like one.
  defp skip(rest, _bracket, 0), do: {:ok, rest}
  defp skip("", _bracket, _depth), do: nil

  defp skip("\"" <> rest, bracket, depth) do
    case Regex.run(~r/\A(?:[^"\\]|\\.)*"/s, rest) do
      [text] -> rest |> String.replace_prefix(text, "") |> skip(bracket, depth)
      nil -> nil
    end
  end

  defp skip(rest, bracket, depth) do
    {char, rest} = String.split_at(rest, 1)

    cond do
      char == bracket -> skip(rest, bracket, depth + 1)
      char == @closing[bracket] -> skip(rest, bracket, depth - 1)
      true -> skip(rest, bracket, depth)
    end
  end
end
