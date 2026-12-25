defmodule TeslaMate.Contract.PageActions do
  @moduledoc """
  What the actions of the user on a page cause: where they lead and what is
  stored. What a page looks like is not part of it.

  `given`: `page`, its path, where a label stands for its id, or `{"car":
  <label>}` for a car on the start page; `browser`, what the browser tells the
  page (`baseUrl`, its address; `referrer`; `tz`); `actions`, one after the
  other: `{"do": <name>, "with": <values>}`. The settings of a car are named
  `car_settings of <label>`.

    * `signed_in` — whether there are tokens; every car has a logger then
    * `import_files` — the files of the import directory, see `csv_import`
    * `logger` — what the logger of the car answers, see `web`

  The result says where opening the page and each action `leads_to`, null if
  the page stays. With `signed_in` it adds whether the user is at the end,
  with `logger` the calls it got and with `import_files` the runs.
  """
  @behaviour TeslaMate.Contract

  import Ecto.Query
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias TeslaMate.{Api, Auth, Contract, Import, Log, Repair, Repo, Settings, Vehicles}
  alias TeslaMate.Contract.Database
  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMateWeb.CarLive

  @endpoint TeslaMateWeb.Endpoint
  @import_fixtures Path.expand("../../fixtures/import", __DIR__)

  defmodule Logger do
    @moduledoc "Answers for the vehicle process, under its name, and notes the calls."
    use GenServer

    def start_link({name, replies}),
      do: GenServer.start_link(__MODULE__, {replies, []}, name: name)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:busy?, _from, state), do: {:reply, false, state}
    def handle_call(:calls, _from, {_, calls} = state), do: {:reply, Enum.reverse(calls), state}

    def handle_call(call, _from, {replies, calls}),
      do: {:reply, Map.fetch!(replies, to_string(call)), {replies, [call | calls]}}
  end

  @impl true
  def run(given) do
    [page, actions, browser, signed_in?, import_files, logger] =
      Contract.take!(
        given,
        ["page", "actions"],
        ["browser", "signed_in", "import_files", "logger"]
      )

    # The test is linked to the page, which ends when it leads elsewhere.
    Process.flag(:trap_exit, true)
    start_supervised!(@endpoint)
    unless is_nil(signed_in?), do: start_session(signed_in?)
    if import_files, do: start_import(import_files)
    if logger, do: start_logger(page["car"], logger)

    # The lookup of addresses is not part of the pages.
    with_mock Repair, trigger_run: fn -> :ok end do
      page
      |> open(browser || %{}, signed_in? || false)
      |> act(actions)
      |> put(signed_in?, :signed_in, fn -> Api.signed_in?() end)
      |> put(logger, :logger, fn -> GenServer.call(name(page["car"]), :calls) end)
      |> put(import_files, :imports, fn ->
        wait_for_import()
        Repo.all(from r in Import.Run, order_by: r.id, select: [r.status, r.timezone])
      end)
    end
  end

  defp put(result, nil, _key, _fun), do: result
  defp put(result, _given, key, fun), do: Map.put(result, key, fun.())

  defp open(%{"car" => car}, _browser, _signed_in?) do
    session = %{
      "summary" => %Summary{car: car |> Database.id!() |> Log.get_car!(), state: :online},
      "settings" => Settings.get_global_settings!()
    }

    live_isolated(build_conn(), CarLive.Summary, session: session)
  end

  defp open(path, browser, signed_in?) do
    path = Regex.replace(~r{\w+_\d+(?=/|$)}, path, &(&1 |> Database.id!() |> to_string()))

    # The tests are compiled without the lookup of the tokens.
    build_conn()
    |> Plug.Conn.assign(:signed_in?, signed_in?)
    |> put_connect_params(browser)
    |> live(path)
  end

  defp act({:error, {_kind, %{to: path}}}, []),
    do: %{opening_leads_to: labelled(path), actions: []}

  defp act({:ok, view, _html}, actions) do
    %{opening_leads_to: nil, actions: Enum.map(actions, &leads_to(&1, view))}
  end

  defp leads_to(%{"do" => action} = step, view) do
    case render_hook(view, action, values(Map.get(step, "with", %{}))) do
      {:error, {_kind, %{to: path}}} -> path
      _html -> redirected(view)
    end
    |> labelled()
  end

  # The ids of the case are negative.
  defp labelled(nil), do: nil

  defp labelled(path),
    do: Regex.replace(~r/car=(-\d+)/, path, &"car=#{label(&1, &2)}")

  defp label(_match, id), do: Database.label("cars", String.to_integer(id))

  # Labels stand for ids, which a form sends as text and has in its name for
  # the settings of a car.
  defp values(%{} = values) do
    Map.new(values, fn
      {"car_settings of " <> car, value} -> {"car_settings_#{Database.id!(car)}", values(value)}
      {key, value} -> {key, values(value)}
    end)
  end

  defp values(value) when is_binary(value),
    do: if(value =~ ~r/^[a-z_]+_\d+$/, do: to_string(Database.id!(value)), else: value)

  defp values(value), do: value

  # What the page does in the background is over first. A page that leads
  # elsewhere goes down, before or while it is asked.
  defp redirected(view) do
    case render_async(view, 2_000) do
      {:error, {_kind, %{to: path}}} ->
        path

      _html ->
        # Answered only after the outcome of the background work is handled.
        :sys.get_state(view.pid)
        redirected(view, 0)
    end
  catch
    :exit, {{:shutdown, {_kind, %{to: path}}}, _call} -> path
    :exit, _reason -> redirected(view, 1_000)
  end

  defp redirected(view, wait_ms) do
    {path, _flash} = assert_redirect(view, wait_ms)
    path
  rescue
    ArgumentError -> nil
  end

  defp wait_for_import(attempts \\ 500)
  defp wait_for_import(0), do: raise("the import does not end")

  defp wait_for_import(attempts) do
    if Import.running?() do
      Process.sleep(10)
      wait_for_import(attempts - 1)
    end
  end

  defp start_session(signed_in?) do
    # The session renews its tokens on start otherwise, see api_session.
    Application.put_env(:teslamate, :disable_token_refresh, true)
    on_exit(fn -> Application.delete_env(:teslamate, :disable_token_refresh) end)

    start_supervised!(TeslaMate.Vault)
    if signed_in?, do: :ok = Auth.save(%{token: "access-1", refresh_token: "refresh-1"})
    start_supervised!(Api)
    start_supervised!({Vehicles, vehicle: Contract.VehicleDiscovery.Logger})
  end

  defp start_logger(car, replies) do
    replies = Map.new(replies, fn {call, reply} -> {call, reply(reply)} end)
    start_supervised!({__MODULE__.Logger, {name(car), replies}})
  end

  defp reply("ok"), do: :ok
  defp reply(reason), do: {:error, String.to_atom(reason)}

  defp name(car), do: :"#{Database.id!(car)}"

  defp start_import(files) do
    directory =
      Path.join(System.tmp_dir!(), "contract_page_#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    for {name, source} <- files,
        do: File.cp!(Path.join(@import_fixtures, source), Path.join(directory, name))

    start_supervised!({Import, directory: directory})
  end
end
