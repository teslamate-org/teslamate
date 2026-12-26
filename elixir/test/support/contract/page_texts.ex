defmodule TeslaMate.Contract.PageTexts do
  @moduledoc """
  What a page says: its texts in their order and what the user can choose, enter
  and follow there. How it looks is not part of it.

  `given`: `page`, `browser`, `actions` and the other keys of the contract
  `page_actions`; the texts are those after the last action. The language is the
  `locale` in the path. `part` is what counts: `"page"` (the default), `"frame"`,
  what surrounds every page, `"words"`, only the texts of the page, each once,
  `"next_page"`, the page that the last action leads to, or `"next_frame"`, what
  surrounds that page.

  `update` is a newer version of TeslaMate that is out. `encryption_key` is
  `"missing"` or `"changed"` since the tokens were stored. `import_status` is what
  the import reports, with the attributes of `TeslaMate.Import.Status`. `tesla`
  (`"answers"` or `"does not answer"`) starts the logger of the car on the page,
  which asks Tesla before the page is opened.

  The result lists texts as strings and everything else as an object:

    * `title`, of the page, which the browser shows
    * `link` with `to`, `button`, if `disabled`
    * `field` with its `value` and `placeholder`, `checkbox`, if `checked`, and
      `select` with the `options` and the one `selected`. Of more than a hundred
      options, such as the time zones, it has the selected one only
    * `tooltip`, `label` (read out by a screen reader), `label_then`, the one after
      a click, `asks`, the question before something is done, and `meanwhile`,
      what a button says while it is done
    * `map` with its `zoom`, `local_time` and `local_times`, shown in the time
      zone of the browser, or `local_time_in_min`, how far ahead that time is

  The version is `$teslamate_version` and the commit it was built from `$commit`,
  if they are those of the repository. `TZ` in `env` is the time zone of the
  server.
  """
  @behaviour TeslaMate.Contract

  defmodule Tesla do
    @moduledoc "Answers the logger of a car that the request failed, or not at all."
    def get_vehicle("answers", _id), do: {:error, :timeout}
    def get_vehicle("does not answer", _id), do: Process.sleep(:infinity)
  end

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]
  import Mock
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest, only: [live: 2, render: 1]

  alias TeslaMate.Contract.{ApiSession, Database, PageActions}
  alias TeslaMate.Import.{RejectedRow, Status}
  alias TeslaMate.{Api, Log, Repo, Updater, Vault}
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Version.Revision
  alias TeslaMateWeb.Plugs.Locale

  @endpoint TeslaMateWeb.Endpoint
  @root Path.expand("../../../..", __DIR__)
  @external_resource Path.join(@root, "VERSION")
  @words [:title, :link, :button, :tooltip, :label, :label_then, :asks, :meanwhile, :placeholder]
  @version @root |> Path.join("VERSION") |> File.read!() |> String.trim()

  @impl true
  def run(given) do
    {part, given} = Map.pop(given, "part", "page")
    {update, given} = Map.pop(given, "update")
    {encryption_key, given} = Map.pop(given, "encryption_key")
    {import_status, given} = Map.pop(given, "import_status")
    {tesla, given} = Map.pop(given, "tesla")
    if encryption_key, do: encryption_key(encryption_key)
    if tesla, do: start_logger(given["page"]["car"], tesla)
    look_up_time_zone_again()

    with_mock Updater, [:passthrough], get_update: fn -> update end do
      given
      |> Map.put_new("actions", [])
      |> PageActions.visit(fn _result, view ->
        if import_status, do: send(view.pid, import_status(import_status))
        html(part, given, view)
      end)
      |> read(part)
    end
  end

  defp start_logger(car, tesla) do
    car = car |> Database.id!() |> Log.get_car!() |> Repo.preload(:settings)
    :ok = Vehicle.subscribe_to_fetch(car.id)

    # With the real intervals it asks once.
    deps = [deps_api: {__MODULE__.Tesla, tesla}, deps_clock: Vehicle.Clock.Real]
    start_supervised!({Vehicle, [name: :"#{car.id}", car: car] ++ deps})
    asks? = tesla == "does not answer"

    receive do
      {:status, ^asks?} -> :ok
    after
      5_000 -> raise "the logger does not ask Tesla"
    end
  end

  # It is looked up once and then kept, which would keep that of an earlier case.
  defp look_up_time_zone_again do
    before = Application.get_env(:timex, :local_timezone)
    Application.delete_env(:timex, :local_timezone)
    on_exit(fn -> Application.put_env(:timex, :local_timezone, before) end)
  end

  defp encryption_key("missing") do
    config = Application.fetch_env!(:teslamate, Vault)
    Application.put_env(:teslamate, Vault, Keyword.put(config, :key, nil))
    on_exit(fn -> Application.put_env(:teslamate, Vault, config) end)
  end

  defp encryption_key("changed") do
    ApiSession.store_with_another_key(%{"access" => "access-1", "refresh" => "refresh-1"})
    start_supervised!(Vault)
  end

  defp import_status(status) do
    struct!(
      Status,
      Enum.map(status, fn {key, value} -> status(String.to_atom(key), value) end)
    )
  end

  defp status(:state, state), do: {:state, String.to_atom(state)}
  defp status(:message, %{"reason" => reason}), do: {:message, String.to_atom(reason)}
  defp status(:date_limit_row, row), do: {:date_limit_row, rejected(row)}
  defp status(:rejection_examples, rows), do: {:rejection_examples, Enum.map(rows, &rejected/1)}

  defp status(:files, files) do
    {:files,
     for(
       %{"path" => path, "date" => date, "complete" => complete?} <- files,
       do: %{path: path, date: date, complete: complete?}
     )}
  end

  defp status(key, value), do: {key, value}

  defp rejected(%{"file" => file, "row" => row, "reason" => reason} = rejected),
    do: RejectedRow.new(file, row, String.to_atom(reason), rejected["fields"] || [])

  defp html("frame", %{"page" => path}, _view),
    do: build_conn() |> get(path) |> html_response(200) |> Floki.parse_document!()

  defp html("next_frame", given, _view) do
    {conn, path} = next(given)
    conn |> get(path) |> html_response(200) |> Floki.parse_document!()
  end

  defp html("next_page", given, _view) do
    {conn, path} = next(given)
    {:ok, view, _html} = live(conn, path)
    html(view)
  end

  defp html(_part, _given, view) when not is_nil(view), do: html(view)

  defp html(view) do
    title = :sys.get_state(view.pid).socket.assigns[:page_title]
    page = view |> render() |> Floki.parse_fragment!()
    if title, do: [{"title", [], [title]} | page], else: page
  end

  # Where the last action led to, with the message the page left and the language
  # of the session.
  defp next(%{"page" => page}) do
    {path, flash} = PageActions.led_to()
    query = URI.decode_query(URI.parse(page).query || "")

    # The tests are compiled without the lookup of the tokens.
    conn =
      build_conn()
      |> Plug.Conn.assign(:signed_in?, Api.signed_in?())
      |> init_test_session(%{Locale.session_key() => query["locale"]})
      |> fetch_flash()
      |> Phoenix.Controller.merge_flash(flash)

    {conn, path}
  end

  # The page itself is left out of its frame.
  defp read(html, frame) when frame in ["frame", "next_frame"],
    do: html |> Floki.filter_out("[data-phx-session]") |> texts()

  defp read(html, page) when page in ["page", "next_page"], do: texts(html)

  defp read(html, "words") do
    html
    |> texts()
    |> Enum.flat_map(fn
      %{select: _name} -> []
      %{} = item -> for key <- @words, word = item[key], do: word
      text -> [text]
    end)
    |> Enum.uniq()
    |> List.delete("")
  end

  defp texts(nodes) when is_list(nodes), do: Enum.flat_map(nodes, &texts/1)

  defp texts(text) when is_binary(text) do
    case squeeze(text) do
      "" -> []
      text -> [text]
    end
  end

  defp texts({tag, attributes, children}) do
    attributes = Map.new(attributes)
    if hidden?(tag, attributes), do: [], else: element(tag, attributes, children)
  end

  defp texts(_comment_or_doctype), do: []

  defp hidden?(tag, _attributes) when tag in ["script", "style"], do: true
  defp hidden?("input", _attributes), do: false

  defp hidden?(_tag, attributes) do
    classes = attributes |> Map.get("class", "") |> String.split()

    "is-hidden" in classes or "is-invisible" in classes or
      ("modal" in classes and "is-active" not in classes)
  end

  defp element("input", %{"type" => "checkbox"} = attributes, _children),
    do: [%{checkbox: name(attributes), checked: is_map_key(attributes, "checked")}]

  # What a checkbox that is not checked sends.
  defp element("input", %{"type" => "hidden", "value" => "false"}, _children), do: []

  defp element("input", attributes, _children) do
    [
      %{field: name(attributes), value: attributes["value"]}
      |> add(:placeholder, attributes["placeholder"])
      |> add(:disabled, attributes["type"] != "hidden" and disabled(attributes))
    ]
  end

  defp element("title", _attributes, children), do: [%{title: words(children)}]

  defp element("select", attributes, children) do
    options =
      for {"option", option, text} <- children, do: {squeeze(Floki.text(text)), Map.new(option)}

    selected = Enum.find(options, &is_map_key(elem(&1, 1), "selected"))
    {selected, _attributes} = selected || List.first(options)

    [
      %{select: name(attributes), selected: selected}
      |> add(:options, length(options) <= 100 && Enum.map(options, &elem(&1, 0)))
      |> add(:disabled, disabled(attributes))
    ]
  end

  defp element("option", _attributes, _children), do: []

  defp element("button", attributes, children), do: [button(attributes, children)]

  defp element("a", %{"href" => "#", "class" => "button" <> _} = attributes, children),
    do: [button(attributes, children)]

  defp element("a", %{"href" => to} = attributes, children) when to != "#",
    do: [
      %{link: words(children), to: address(to)}
      |> add(:label, children |> Floki.attribute("img", "alt") |> List.first())
      |> described(attributes)
    ]

  defp element("figure", %{"data-zoom" => zoom} = attributes, children),
    do: [%{map: %{zoom: String.to_integer(zoom)}} | described(attributes) ++ texts(children)]

  defp element(_tag, %{"data-date" => time}, _children), do: [local_time(time)]

  defp element(_tag, %{"data-start_date" => from, "data-end_date" => to}, _children),
    do: [%{local_times: [from, to]}]

  defp element("img", attributes, _children), do: [%{label: attributes["alt"]}]
  defp element(_tag, attributes, children), do: described(attributes) ++ texts(children)

  # A time the page works out is told by how far ahead it is.
  defp local_time(time) do
    {:ok, at, 0} = DateTime.from_iso8601(time)

    case DateTime.diff(at, DateTime.utc_now(), :second) do
      ahead when ahead in 0..604_800 -> %{local_time_in_min: round(ahead / 60)}
      _other -> %{local_time: time}
    end
  end

  defp button(attributes, children) do
    %{button: words(children)}
    |> add(:disabled, disabled(attributes))
    |> described(attributes)
  end

  defp described(attributes) do
    for {key, value} <- described(%{}, attributes), do: %{key => value}
  end

  defp described(item, attributes) do
    item
    |> add(:tooltip, attributes["data-tooltip"])
    |> add(:label, attributes["aria-label"])
    |> add(:label_then, attributes["data-exit-label"])
    |> add(:asks, attributes["data-msg"] || attributes["data-confirm"])
    |> add(:meanwhile, attributes["phx-disable-with"])
  end

  defp disabled(attributes), do: is_map_key(attributes, "disabled")

  defp add(item, _key, nothing) when nothing in [nil, false, ""], do: item
  defp add(item, key, value), do: Map.put(item, key, value)

  # `geo_fence[name]` is the name; the id of a car or a charge does not matter.
  defp name(attributes) do
    name = attributes["name"] || attributes["id"]
    name = Regex.replace(~r/[_\[]-\d+\]?/, name, "")
    ~r/\w+/ |> Regex.scan(name) |> List.last() |> hd()
  end

  defp address(to) do
    Regex.replace(~r{/geo-fences/(-?\d+)}, to, fn
      _match, "-" <> _ = id ->
        "/geo-fences/" <> Database.label("geofences", String.to_integer(id))

      _match, _new ->
        "/geo-fences/$id"
    end)
  end

  defp words(nodes), do: nodes |> Floki.text(sep: " ") |> squeeze()

  defp squeeze(text) do
    text
    |> String.replace("\u00A0", " ")
    |> String.split()
    |> Enum.join(" ")
    |> name_version()
    # They go on.
    |> String.replace(~r/ for \d+ s$/, " for $n s")
    |> String.replace(~r"/\S+/contract_[0-9a-f]{16}", "$directory")
  end

  # Looking up the revision takes a while, so only where it can occur.
  defp name_version(text) do
    if String.contains?(text, @version),
      do:
        String.replace(
          text,
          "#{@version} (#{Revision.current(@root)})",
          "$teslamate_version ($commit)"
        ),
      else: text
  end
end
