defmodule TeslaMate.Contract do
  @moduledoc """
  Contracts: what TeslaMate does at one boundary, as language-neutral JSON.

  A contract file states inputs and the outcome they must have. The Elixir
  code is checked against it here; the Rust port reads the same file, unchanged
  (`rust/src/db/tests/contracts.rs`). The characterization harness
  (`TeslaMate.Characterization`) replays whole vehicle and import runs; a
  contract covers one operation next to them: a request to Tesla and what its
  answer means, a tariff applied to a charge, the export of a drive.

  ## Layout

      test/fixtures/contracts/<subject>.json     # the cases
      test/support/contract/<subject>.ex         # the driver, TeslaMate.Contract.<Subject>

  The driver translates a case into calls of the Elixir code and holds no
  expectation. Both are paired by name: a file without a driver, or a driver
  without a file, fails the suite.

  ## Format

      {
        "description": "...",
        "common": {"database": {...}, "env": {...}},
        "cases": [
          {
            "name": "...",
            "source": "RFC 7515, section 2",
            "given": {
              "env": {"TESLA_AUTH_HOST": "https://auth.example"},
              "database": {"cars": [{"id": "cars_1", "eid": 1, ...}]},
              "responses": [{"status": 200, "body": {...}}],
              ...
            },
            "expect": {
              "result": ...,
              "logs": ["[warning] ..."],
              "requests": [{"method": "GET", "url": "...", "headers": {...}}],
              "database": {"drives": {"updated": {"drives_1": {"distance": 1.5}}}}
            }
          }
        ]
      }

  `common` is merged into the `given` of every case: maps by key, the rows of
  a table appended to each other; on any other conflict the case wins.

  Three keys of `given` are the harness's, everything else is the subject's
  and documented in its driver:

    * `env` — the environment variables of the case. The variables TeslaMate
      reads (`@variables`) are unset otherwise, so the caller's environment
      never decides a case.
    * `database` — the rows the operation finds, by table (`Contract.Database`).
    * `responses` — the answers the remote servers give, in the order of the
      requests (`Contract.Http`). A request without an answer left raises, so
      no case ever reaches the network.

  `expect` mirrors them. `result` is what the operation returns. `requests`
  is present if `responses` is given, `database` if `database` is given; the
  latter holds only what the operation changed, and any change that is not
  listed is a failure.

  `logs` is what the operation logs, word for word and in this order
  (`TeslaMate.LogMessages`), and present if it logs anything. What differs
  from run to run is named: an id is `$id_<n>`, the n of its label, or `$id`
  for a new row, and the directory of the case `$directory`. Messages without an
  order between them are `{"at_the_same_time": [[...], [...]]}`: each list is in
  its order.

  ## Expectations are written, not recorded

  There is no record mode on purpose. A recorded value says what the code
  does, which is the right question for a replay of a whole drive. A contract
  is small enough to say what is correct: the value comes from a
  specification, the documentation or the calculation itself, and `source`
  names it where it is not evident.

  ## Pinned bugs

  Where the code is wrong, the case expects the wrong outcome and names the
  issue in `pins`:

      "pins": "#1234: a missing price per minute crashes the completion"

  The fix corrects `expect` and drops `pins`, so its diff shows what changed.
  `name` and `source` state the case and what is correct, not the wrong
  outcome: they stay. An operation that raises has the exception as `crash`
  in place of a `result`. Only a pinned case can expect that: any other
  exception fails the test.
  """

  import ExUnit.Assertions

  alias __MODULE__.{Database, Http}
  alias TeslaMate.LogMessages

  defmodule Case do
    @moduledoc "One case of a contract file, with `common` merged into `given`."
    defstruct [:subject, :name, :pins, :given, :expect]
  end

  @doc """
  Runs the operation of the subject. Gets `given` without the harness's keys
  and returns a JSON value.
  """
  @callback run(given :: map) :: term

  @doc "The message without what differs from run to run, if the subject logs that."
  @callback logged(message :: String.t()) :: String.t()

  @optional_callbacks logged: 1

  @fixtures Path.expand("../fixtures/contracts", __DIR__)
  @drivers Path.expand("contract", __DIR__)

  # The files below @drivers that are part of the harness, not drivers.
  @harness_modules ~w(database http timers)

  # Every variable the code under contract reads at run time.
  @variables ~w(TESLA_API_HOST TESLA_API_POOL_SIZE HTTP_POOL_TIMEOUT TESLA_AUTH_HOST TESLA_AUTH_PATH
                TESLA_AUTH_CLIENT_ID TESLA_WSS_HOST TESLA_WSS_USE_VIN
                TESLA_WSS_TLS_ACCEPT_INVALID_CERTS TESLAFI_IMPORT_VEHICLE_ID TOKEN
                NOMINATIM_API_HOST NOMINATIM_PROXY HTTP_POOL_SIZE POLLING_ASLEEP_INTERVAL POLLING_CHARGING_INTERVAL
                POLLING_DRIVING_INTERVAL POLLING_ONLINE_INTERVAL POLLING_DEFAULT_INTERVAL
                POLLING_MINIMUM_INTERVAL DATABASE_USER DATABASE_PASS DATABASE_HOST DATABASE_PORT
                DATABASE_NAME DATABASE_SOCKET_DIR DATABASE_POOL_SIZE DATABASE_TIMEOUT DATABASE_SSL
                DATABASE_SSL_CA_CERT_FILE DATABASE_SSL_SNI DATABASE_IPV6 PORT
                HTTP_BINDING_ADDRESS SOCKET_PERM VIRTUAL_HOST URL_PATH CHECK_ORIGIN
                SECRET_KEY_BASE SIGNING_SALT DISABLE_MQTT MQTT_HOST MQTT_PORT MQTT_USERNAME
                MQTT_PASSWORD MQTT_TLS MQTT_TLS_ACCEPT_INVALID_CERTS MQTT_NAMESPACE MQTT_IPV6
                MQTT_HOME_ASSISTANT_DISCOVERY MQTT_HOME_ASSISTANT_DISCOVERY_URL
                MQTT_HOME_ASSISTANT_DISCOVERY_PREFIX DEFAULT_GEOFENCE IMPORT_DIR SRTM_CACHE
                ENCRYPTION_KEY TZDATA_DIR TZ)

  @doc "Every case of every contract file, in the order of the files."
  def cases do
    for subject <- subjects(),
        contract = read!(subject),
        kase <- Map.fetch!(contract, "cases") do
      %Case{
        subject: subject,
        name: Map.fetch!(kase, "name"),
        pins: Map.get(kase, "pins"),
        given: merge(Map.get(contract, "common", %{}), Map.fetch!(kase, "given")),
        expect: Map.fetch!(kase, "expect")
      }
    end
  end

  @doc "The names of the contract files."
  def subjects, do: names(@fixtures, ".json")

  @doc "The names of the drivers."
  def drivers, do: names(@drivers, ".ex") -- @harness_modules

  @doc "What is wrong with the contract files themselves, as messages."
  def format_errors do
    for subject <- subjects(), error <- format_errors(subject, read!(subject)), do: error
  end

  @doc false
  def format_errors(subject, contract) do
    cases = Map.get(contract, "cases", [])
    names = Enum.map(cases, &Map.get(&1, "name"))

    unknown_keys(subject, contract, ~w(description common cases)) ++
      unknown_keys("#{subject}, common", Map.get(contract, "common", %{}), ~w(database env)) ++
      Enum.flat_map(cases, &case_errors("#{subject}, #{&1["name"]}", &1)) ++
      if(cases == [], do: ["#{subject}: no cases"], else: []) ++
      for(name <- Enum.uniq(names -- Enum.uniq(names)), do: "#{subject}: two cases #{name}")
  end

  defp unknown_keys(where, map, known) do
    for key <- Map.keys(map) -- known, do: "#{where}: unknown key #{inspect(key)}"
  end

  defp case_errors(where, kase) do
    unknown_keys(where, kase, ~w(name source pins given expect)) ++
      pin_errors(where, kase["pins"], kase["expect"])
  end

  defp pin_errors(where, nil, %{"crash" => _}), do: ["#{where}: a crash without pins"]
  defp pin_errors(_where, nil, _expect), do: []

  defp pin_errors(where, pins, _expect) do
    if pins =~ ~r/^#\d+: ./, do: [], else: ["#{where}: pins names no issue, as in #1234: ..."]
  end

  @doc "Runs the case and compares its outcome with `expect`."
  def check(%Case{} = kase) do
    actual = kase |> run() |> order_logs(kase.expect["logs"])

    assert actual == kase.expect, """
    #{kase.subject}: #{kase.name}
    #{if kase.pins, do: "pins #{kase.pins}; if this is the fix, correct expect and drop pins"}

    expected: #{Jason.encode!(kase.expect, pretty: true)}

    actual:   #{Jason.encode!(actual, pretty: true)}
    """
  end

  # The messages in the form the case expects them, if they are in one of the
  # orders it allows.
  @doc false
  def order_logs(%{"logs" => logs} = actual, expected) when is_list(expected) do
    if one_of_the_orders?(logs, expected), do: %{actual | "logs" => expected}, else: actual
  end

  def order_logs(actual, _expected), do: actual

  defp one_of_the_orders?([], []), do: true

  defp one_of_the_orders?(logs, [%{"at_the_same_time" => lists} | expected]) do
    {logs, rest} = Enum.split(logs, lists |> Enum.map(&length/1) |> Enum.sum())
    interleaved?(logs, lists) and one_of_the_orders?(rest, expected)
  end

  defp one_of_the_orders?([message | logs], [message | expected]),
    do: one_of_the_orders?(logs, expected)

  defp one_of_the_orders?(_logs, _expected), do: false

  defp interleaved?([], lists), do: Enum.all?(lists, &(&1 == []))

  defp interleaved?([message | logs], lists) do
    lists
    |> Enum.with_index()
    |> Enum.any?(fn
      {[^message | rest], index} -> interleaved?(logs, List.replace_at(lists, index, rest))
      {_list, _index} -> false
    end)
  end

  @doc "Runs the case and returns its outcome, in the form of `expect`."
  def run(%Case{given: given} = kase) do
    driver = driver!(kase.subject)
    {env, given} = Map.pop(given, "env", %{})
    {database, given} = Map.pop(given, "database")
    {responses, given} = Map.pop(given, "responses")

    with_env(env, fn ->
      highest_ids = Database.seed!(database || %{})
      before = Database.snapshot(highest_ids)

      {{outcome, requests}, logs} =
        LogMessages.capture(fn _capture ->
          Http.answer(responses || [], fn -> outcome(kase, driver, given) end)
        end)

      outcome
      |> put_if(if(logs != [], do: logs), "logs", fn -> Enum.map(logs, &logged(&1, driver)) end)
      |> put_if(responses, "requests", fn -> requests end)
      |> put_if(database, "database", fn ->
        Database.changes(before, Database.snapshot(highest_ids))
      end)
    end)
  end

  defp outcome(%Case{expect: %{"crash" => _}}, driver, given) do
    %{"result" => json(driver.run(given))}
  rescue
    error -> %{"crash" => inspect(error.__struct__)}
  end

  defp outcome(%Case{}, driver, given), do: %{"result" => json(driver.run(given))}

  defp logged(message, driver) do
    message =
      message
      |> Database.label_ids()
      |> String.replace(~r"/\S+/contract_[0-9a-f]{16}", "$directory")

    if function_exported?(driver, :logged, 1), do: driver.logged(message), else: message
  end

  @doc """
  Splits `given` into the values of `required`, which must be there, followed
  by those of `optional`, nil when absent. Any other key raises: a misspelled
  one would otherwise leave the case green without testing what it says.
  """
  def take!(given, required, optional \\ []) do
    case Map.keys(given) -- (required ++ optional) do
      [] -> Enum.map(required, &Map.fetch!(given, &1)) ++ Enum.map(optional, &Map.get(given, &1))
      unknown -> raise ArgumentError, "unknown keys in given: #{Enum.join(unknown, ", ")}"
    end
  end

  @doc """
  The path of a directory for the case, which it has to create. No other test run
  has the same one, and it is removed at the end.
  """
  def directory do
    name = "contract_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    path = Path.join(System.tmp_dir!(), name)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  @doc "The errors of a changeset by field, with their values filled in."
  def errors(%Ecto.Changeset{} = changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _match, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  defp driver!(subject) do
    driver = Module.concat(__MODULE__, Macro.camelize(subject))

    unless Code.ensure_loaded?(driver) do
      raise ArgumentError, "no driver #{inspect(driver)} for the contract #{subject}"
    end

    driver
  end

  # The result as a reader of the JSON file sees it: atoms as strings,
  # decimals as numbers.
  defp json(result), do: result |> plain() |> Jason.encode!() |> Jason.decode!()

  defp plain(%Decimal{} = decimal), do: Decimal.to_float(decimal)
  defp plain(%_{} = struct), do: struct
  defp plain(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, plain(v)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  defp put_if(map, nil, _key, _fun), do: map
  defp put_if(map, _present, key, fun), do: Map.put(map, key, fun.())

  defp with_env(env, fun) do
    for name <- Map.keys(env) -- @variables do
      raise ArgumentError, "the harness does not isolate the variable #{name}, see @variables"
    end

    before = Map.new(@variables, &{&1, System.get_env(&1)})

    try do
      put_env(Map.merge(Map.new(@variables, &{&1, nil}), env))
      fun.()
    after
      put_env(before)
    end
  end

  defp put_env(env) do
    Enum.each(env, fn
      {name, nil} -> System.delete_env(name)
      {name, value} -> System.put_env(name, value)
    end)
  end

  defp merge(common, given) do
    Map.merge(common, given, fn
      "database", tables, more -> Map.merge(tables, more, fn _table, a, b -> a ++ b end)
      _key, %{} = a, %{} = b -> Map.merge(a, b)
      _key, _common, value -> value
    end)
  end

  defp read!(subject) do
    @fixtures |> Path.join("#{subject}.json") |> File.read!() |> Jason.decode!()
  end

  defp names(directory, extension) do
    directory
    |> File.ls!()
    |> Enum.filter(&(Path.extname(&1) == extension))
    |> Enum.map(&Path.basename(&1, extension))
    |> Enum.sort()
  end
end
