defmodule TeslaMate.Contract.PageActions do
  @moduledoc """
  What the actions of the user on a page cause: where they lead and what is
  stored. What a page says is the subject of the contract `page_texts`.

  `given`: `page`, its path, where a label stands for its id, or `{"car":
  <label>}` for a car on the start page, with `shown`, what the car reports,
  `for_min`, how long it has been in its state, and `locale`, the language of the
  session; `browser`, what the browser tells the
  page (`baseUrl`, its address; `referrer`; `tz`); `actions`, one after the
  other: `{"do": <name>, "with": <values>}`. The settings of a car are named
  `car_settings of <label>`. `times` is how often the user acts before a server
  answers. `{"elsewhere": "sign_out"}` happens in another window, and
  `{"later_ms": <time>}` ends every wait of the page that takes no longer, as if
  that time had passed since the action before. `{"asks_tesla": <boolean>}` is
  the message of the logger that it asks Tesla for the car, or no longer does,
  and `{"reports": <shown>}` the one with new values of the car.

    * `signed_in` — whether there are tokens; every car has a logger then
    * `import_files` — the files of the import directory, see `csv_import`
    * `interrupted_import` — the time zone of an import of this directory that
      was running when TeslaMate went down
    * `logger` — what the logger of the car answers, see `web`, and whether it
      is `busy` asking Tesla

  The result says where opening the page and each action `leads_to`, null if
  the page stays. With `signed_in` it adds whether the user is at the end,
  with `logger` the calls it got and with `import_files` the runs. On the page
  for the cost of a charge, it says where `back_leads_to`.
  """
  @behaviour TeslaMate.Contract

  import Ecto.Query
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Phoenix.PubSub
  alias TeslaMate.{Api, Auth, Contract, Import, Log, Repair, Repo, Settings, Vehicles}
  alias TeslaMate.Contract.{Database, Http, Timers}
  alias TeslaMate.Locations.Geocoder
  alias TeslaMate.Vehicles.Vehicle.Summary
  alias TeslaMateWeb.CarLive
  alias TeslaMateWeb.Plugs.Locale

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
    def handle_call(:busy?, _from, {replies, _calls} = state),
      do: {:reply, Map.get(replies, "busy", false), state}

    def handle_call(:calls, _from, {_, calls} = state), do: {:reply, Enum.reverse(calls), state}

    def handle_call(call, _from, {replies, calls}),
      do: {:reply, Map.fetch!(replies, to_string(call)), {replies, [call | calls]}}
  end

  @impl true
  def run(given), do: visit(given, fn result, _view -> result end)

  @doc """
  Opens the page and acts as `given` says. `fun` gets the result and the page,
  nil if opening it leads elsewhere. `led_to/0` returns where the last action
  that did so led to, with the message the page left for the next one.
  """
  def visit(given, fun) do
    [page, actions, browser, signed_in?, import_files, interrupted, logger] =
      Contract.take!(
        given,
        ["page", "actions"],
        ["browser", "signed_in", "import_files", "interrupted_import", "logger"]
      )

    # The test is linked to the page, which ends when it leads elsewhere.
    Process.flag(:trap_exit, true)
    start_supervised!(@endpoint)
    unless is_nil(signed_in?), do: start_session(signed_in?)
    if import_files, do: start_import(import_files, interrupted)
    if logger, do: start_logger(page["car"], logger)

    # The tests are compiled with a stand-in for the geocoder; here it passes on
    # to the real one. The lookup of missing addresses is not part of the pages.
    with_mocks [
      {GeocoderMock, [:passthrough], details: &Geocoder.details/2},
      {Repair, [], trigger_run: fn -> :ok end}
    ] do
      opened = open(page, browser || %{}, signed_in? || false)

      opened
      |> act(actions)
      |> put(signed_in?, :signed_in, fn -> Api.signed_in?() end)
      |> put(logger, :logger, fn -> GenServer.call(name(page["car"]), :calls) end)
      |> put(import_files, :imports, fn ->
        wait_for_import()
        Repo.all(from r in Import.Run, order_by: r.id, select: [r.status, r.timezone])
      end)
      |> fun.(view(opened))
    end
  end

  def led_to do
    receive do
      {__MODULE__, path, flash} -> led_to() || {path, flash}
    after
      0 -> nil
    end
  end

  defp view({:ok, view, _html}), do: view
  defp view({:error, _elsewhere}), do: nil

  defp put(result, nil, _key, _fun), do: result
  defp put(result, _given, key, fun), do: Map.put(result, key, fun.())

  defp open(%{"car" => car} = page, _browser, _signed_in?) do
    summary = summary(car |> Database.id!() |> Log.get_car!(), page["shown"], page["for_min"])

    session = %{
      "summary" => summary,
      "settings" => Settings.get_global_settings!(),
      Locale.session_key() => page["locale"]
    }

    live_isolated(build_conn(), CarLive.Summary, session: session)
  end

  defp open(path, browser, signed_in?) do
    path = with_ids(path)
    browser = Map.new(browser, fn {key, value} -> {key, with_ids(value)} end)

    # The tests are compiled without the lookup of the tokens.
    build_conn()
    |> Plug.Conn.assign(:signed_in?, signed_in?)
    |> put_connect_params(browser)
    |> live(path)
  end

  defp summary(car, shown, for_min) do
    since = for_min && DateTime.add(DateTime.utc_now(), -round(for_min * 60), :second)
    summary = %Summary{car: car, state: :online, since: since}
    struct!(summary, Enum.map(shown || %{}, &shown/1))
  end

  # Not to_existing_atom: the modules that know the names may not be loaded yet.
  defp shown({"state", state}), do: {:state, String.to_atom(state)}

  defp shown({"scheduled_charging_start_time", time}) do
    {:ok, time, 0} = DateTime.from_iso8601(time)
    {:scheduled_charging_start_time, time}
  end

  defp shown({key, value}), do: {String.to_atom(key), value}

  defp with_ids(url),
    do: Regex.replace(~r{\w+_\d+(?=[/?]|$)}, url, &(&1 |> Database.id!() |> to_string()))

  defp act({:error, {_kind, %{to: path}}}, []),
    do: %{opening_leads_to: labelled(path), actions: []}

  defp act({:ok, view, _html}, actions) do
    result = %{opening_leads_to: nil, actions: act_one_by_one(actions, view)}

    case Process.alive?(view.pid) && :sys.get_state(view.pid).socket.assigns do
      %{redirect_to: path} -> Map.put(result, :back_leads_to, path)
      _assigns -> result
    end
  end

  defp act_one_by_one(actions, view) do
    if Enum.any?(actions, &is_map_key(&1, "later_ms")) do
      Timers.record(view.pid, fn set_timers ->
        Enum.map(actions, fn
          %{"later_ms" => ms} -> pass(ms, set_timers.(), view)
          action -> leads_to(action, view)
        end)
      end)
    else
      Enum.map(actions, &leads_to(&1, view))
    end
  end

  defp pass(ms, timers, view) do
    # The database driver has deadlines, whose time is absolute and negative.
    for {pid, timer} when pid == view.pid <- timers,
        timer.ms in 0..ms,
        do: send(pid, timer.message)

    view |> redirected() |> labelled()
  end

  defp leads_to(%{"elsewhere" => "sign_out"}, view) do
    :ok = Api.sign_out()
    view |> redirected() |> labelled()
  end

  defp leads_to(%{"asks_tesla" => asks?}, view),
    do: logger_says(view, "fetch", fn _car -> {:status, asks?} end)

  defp leads_to(%{"reports" => shown}, view),
    do: logger_says(view, "summary", &summary(&1, shown, nil))

  defp leads_to(%{"times" => times} = step, view) do
    %{"do" => action} = step

    Http.while_unanswered(fn ->
      for _n <- 1..times, do: render_hook(view, action, values(Map.get(step, "with", %{})))
    end)

    view |> redirected() |> labelled()
  end

  defp leads_to(%{"do" => action} = step, view) do
    case render_hook(view, action, values(Map.get(step, "with", %{}))) do
      {:error, {_kind, %{to: _path} = leads}} -> note(leads)
      _html -> redirected(view)
    end
    |> labelled()
  end

  defp logger_says(view, topic, message) do
    %{car: car} = :sys.get_state(view.pid).socket.assigns
    topic = "#{Vehicles.Vehicle}/#{topic}/#{car.id}"
    :ok = PubSub.broadcast(TeslaMate.PubSub, topic, message.(car))
    view |> redirected() |> labelled()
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
      {:error, {_kind, %{to: _path} = leads}} ->
        note(leads)

      _html ->
        # Answered only after the outcome of the background work is handled.
        :sys.get_state(view.pid)
        redirected(view, 0)
    end
  catch
    :exit, {{:shutdown, {_kind, %{to: _path} = leads}}, _call} -> note(leads)
    :exit, _reason -> redirected(view, 1_000)
  end

  defp redirected(view, wait_ms) do
    {path, flash} = assert_redirect(view, wait_ms)
    note(%{to: path, flash: flash})
  rescue
    ArgumentError -> nil
  end

  # For led_to/0.
  defp note(%{to: path} = leads) do
    flash =
      case leads[:flash] do
        signed when is_binary(signed) -> Phoenix.LiveView.Utils.verify_flash(@endpoint, signed)
        flash -> flash || %{}
      end

    send(self(), {__MODULE__, path, flash})
    path
  end

  defp wait_for_import(attempts \\ 500)
  defp wait_for_import(0), do: raise("the import does not end")

  defp wait_for_import(attempts) do
    if Import.get_status().state == :running do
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

  defp reply(busy?) when is_boolean(busy?), do: busy?
  defp reply("ok"), do: :ok
  defp reply(reason), do: {:error, String.to_atom(reason)}

  defp name(car), do: :"#{Database.id!(car)}"

  defp start_import(files, interrupted) do
    directory = Contract.directory()
    File.mkdir_p!(directory)

    for {name, source} <- files,
        do: File.cp!(Path.join(@import_fixtures, source), Path.join(directory, name))

    if interrupted do
      source_key = Import.Checkpoint.source_key(directory)
      Repo.insert!(%Import.Run{source_key: source_key, status: :running, timezone: interrupted})
    end

    start_supervised!({Import, directory: directory})
  end
end
