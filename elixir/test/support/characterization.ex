defmodule TeslaMate.Characterization do
  @moduledoc """
  Characterization harness (#5652): replays a recorded sequence of Tesla API
  payloads through the regular `Vehicle` boundary and captures what leaves the
  system — persisted rows and published MQTT messages. No mock call assertions;
  the golden file is the observed outer behaviour.

  ## Layout

      test/fixtures/characterization/
      ├── scenarios/<name>.json   # behaviour scenarios (content)
      ├── goldens/<name>.json     # their approved expectations
      └── selftest/
          ├── scenarios/<name>.json   # harness self-tests (machinery evidence)
          └── goldens/<name>.json

  Place is class: a file's directory decides whether it is a scenario or a
  golden; pairing is the shared basename across the two directories of a tree.
  Self-test goldens are machinery evidence, not behaviour contracts — they
  exist so the harness is verified inside the PR that ships it.

  ## Scenario format

      {
        "description": "...",
        "car": {"eid": 42, "vid": 1000, "vin": "...", "model": "3", "efficiency": 0.153},
        "settings": {"use_streaming_api": false, "suspend_after_idle_min": 999999},
        "geofences": [{"name": "Home", "latitude": 52.5, "longitude": 13.35, "radius": 100}],
        "terrain": [{"latitude": 52.5, "longitude": 13.35, "elevation": 34}],
        "await": {"state": "offline", "drives_closed": 1},
        "expect_restart": true,
        "expect_halt": true,
        "import": true,
        "mqtt": {"discovery": true},
        "seed": {"positions": [{"date": "2024-01-01T00:00:00Z", "latitude": 52.5, ...}],
                 "updates": [{"version": "2026.20.1 abc123", "start_date": "...", ...}]},
        "events": [
          {"vehicle": {<raw Tesla API JSON, decoded by TeslaApi.Vehicle.result/1>}},
          {"snapshot": true, "vehicle": {...}},
          {"error": "vehicle_unavailable"},
          {"error": {"too_many_request": 900}},
          {"stream": "<data:update wire CSV value>"},
          {"stream": "<data:update wire CSV value>", "between_polls": true},
          {"stream_control": "inactive"},
          {"call": "suspend_logging"},
          {"call": "resume_logging"},
          {"call": "resume_logging", "between_polls": true},
          {"call": "summary"},
          {"call": {"update_car_settings": {"suspend_after_idle_min": 1, "suspend_min": 10}}},
          {"call": {"create_geofence": {"name": "Home", "latitude": 52.5, "longitude": 13.35, "radius": 100}}},
          {"clock": 1704067500000},
          {"repair": "elevation"},
          {"repair": "close_drive"}
        ]
      }

  A `snapshot` event serves both the state probe (`get_vehicle`) and the
  subsequent data fetch (`get_vehicle_with_state`) with the same payload,
  mirroring how one observed API response covers both endpoints; the pair
  counts as one serve toward the causal barrier. `"request"` next to a
  `vehicle` names the endpoint that must ask for it, `"state"`
  (`get_vehicle`) or `"vehicle_data"` (`get_vehicle_with_state`): the replay
  fails if the vehicle asks the other one. It shows which polls rely on the
  stream and only check that the car is online.

  An answer contains what the vehicle asks for, as in production: the one to a
  request for the state carries no data, so the replay refuses a `vehicle` with
  data there, unless it is a `snapshot` whose data the same poll asks for. With
  streaming, the vehicle asks only for the state when it starts and while the
  car is asleep, offline or suspended. A scenario with streaming that starts
  online therefore declares three events: the state, the first frame, whose
  numeric power proves the car really online, and the data the vehicle then
  asks for at once.

  A `stream` event is a `data:update` frame in its wire form — the
  comma-separated value string — delivered through the production frame
  handler (`TeslaApi.Stream.handle_frame/2`), tagged with the id the vehicle
  connected the stream with: it decodes and validates the frame and passes
  only a valid one to the receiver, as in production. The frame's `time`
  column, decoded at load time, still advances the replay's clock, also for
  a frame the handler drops. `stream_control` injects a stream status
  event: `"inactive"`, `"vehicle_offline"`, `"too_many_disconnects"`,
  `"tokens_expired"`, `"garbled"` (data that cannot be read), `"connection_failed"`
  or `"connected"`. `{"close_frame": <code or null>}` is the server ending the
  connection with a close frame: it goes through the production handler
  (`TeslaApi.Stream.handle_disconnect/2`) in the process of the connection,
  which is linked to the vehicle as in production. The reconnecting controls `"too_many_disconnects"` and
  `"tokens_expired"` make the vehicle
  disconnect and reconnect the stream inside their handler; the stream seam
  answers that synchronous reconnect, and both interactions carry the serve
  before the delivery.

  Unless declared between two polls (`"between_polls"`, see below), stream
  events are delivered at the serve boundary: when the next API fetch
  arrives, `ApiMock` pushes the pending events — a frame through the frame
  handler, a control directly — to the receiver the vehicle registered when
  connecting the stream, syncs on the vehicle (`:sys.get_state/1` — the
  fetch task is parked inside the mock call while the vehicle is free), and
  only then serves the API event. The interleaving of the events list is
  deterministic, without a wall-clock wait. The delivery runs through a
  proxy task and the proxy loop shared with the call seam
  (`ApiMock.await_proxy/6`): a handler that calls back into the API
  (the reconnecting controls connect a new stream) is answered from the loop
  instead of deadlocking against the sync; a fetch call arriving during a
  stream delivery is a concurrent poll, not part of the delivery, and waits
  for the parked caller. In a replay the stream is a connection stub per
  connect (as in production one WebSockex process per connection): it
  records the vehicle's disconnect cast synchronously and exits, so a
  monitor gets a real `DOWN` at once — the reconnect handler's one-second
  wait never runs. The stub is synced at every serve boundary and at a
  call's completion (`ApiMock.sync_stream/1`): a disconnect the vehicle cast
  before its fetch call is in the stub's mailbox before the sync marker,
  because `send` enqueues at once on one node, so it is recorded —
  attributed to the serve before — before the serve counts. A scenario
  cannot end in a stream or call event: the terminal must be an API event,
  because the causal barrier repeats it — and not in an error event either,
  whose unavailable counter keeps running under repeats. An `error` is a
  reason string (`vehicle_unavailable`, `unknown`, `timeout`, …) or
  `{"too_many_request": <seconds>}`, the rate-limit response `TeslaMate.Api`
  returns as a 3-tuple with the retry-after seconds — served like any error,
  never a terminal (its backoff keeps running under repeats, and it is no
  halt). The barrier also refuses a terminal reached through the probe and
  strict fetch of a single cycle: both serves would come from one fetch and
  prove nothing.

  `"between_polls": true` next to a stream event, a `resume_logging` or a
  `summary` call delivers it while no poll is running, as is the rule in
  production: an answer takes a moment, and seconds to minutes lie between two
  polls. It is for the events that make the vehicle poll before its interval is
  over, and the declared payload is served by that poll: `resume_logging` leads
  to one 1 s later from suspended and at once from asleep or offline, a frame
  to one at once if it proves the car really online, starts or ends a drive,
  reports charging or usage, or comes from a car that was out of reach. So does
  a stream that becomes inactive while suspended or reports the car as offline,
  and one that takes the vehicle down with it: the vehicle starts again.

  Several of these events in a row arrive in the same pause. The last one leads
  to the poll; what comes after it arrives during that poll and is declared
  without the key. So is an event that leads to no poll, unless one that does
  follows in the same pause: the replay refuses the key if no event of the pause
  leads to a poll. A poll that is running has already decided what it asks for,
  so a stream that fails or falls silent while suspended changes only what the
  next poll asks for, as if it had failed in the pause before that one. The
  pause follows the API event of the poll before it. A call shares its instant
  with that API event: after the one that suspends the vehicle, `since` would
  not tell the two apart, so a further poll of the suspended vehicle comes
  first.

  The exception, an event that would lead to a poll but arrives during one, is
  declared without the key: production logs "Fetch already in progress ..." and
  sends no second request. The scenarios that pin it end in `_during_poll` or
  name it in their description.

  A `call` event performs a user action on the vehicle; allowed are
  `"suspend_logging"`, `"resume_logging"`, `"summary"` and
  `{"update_car_settings": {<attrs>}}` and `{"create_geofence": {<attrs>}}`
  — the whitelist grows with the
  conversion PRs whose scenarios first need an action. `resume_logging`
  replies `"ok"`; from asleep or offline the vehicle also raises its polling
  rate and queues an immediate fetch, which production drops while a fetch
  task is running (`Vehicle.handle_event/4` matches `task: nil`) — and at
  the serve boundary a fetch is always parked, so the declared payload is
  served by that parked poll, not by a resume fetch. `summary` replies the
  `Summary` the UI would get, pinned as canonical JSON: keys sorted, `car`
  replaced by `"$car"`, `since` as the value the replay clock produced,
  `geofence` as its name — what the summary's consumers read of it —,
  values as Jason encodes them. `update_car_settings` runs the production
  `Settings.update_car_settings/2` (changeset, `car_settings` row) and sends
  the persisted struct to the vehicle exactly as the PubSub broadcast would;
  its reply is `"ok"` or the changeset errors, pinned in `calls`. The attrs
  are checked statically: only the six settings fields, a non-empty map, and
  never `enabled` — that toggle restarts the vehicle supervisor
  (`Vehicles.restart/0`), which is outside the replay. The suspend handler
  fetches vehicle data synchronously while handling the call, so `ApiMock`
  delivers the call through a proxy task and answers that strict fetch from
  the event queue: the scenario declares the strict-fetch response as the
  API event directly after the call, and its serve counts like any other
  (index, barrier, vacuity). A settings toggle connects or disconnects the
  stream inside the call handler; the call seam answers the synchronous
  connect and records the disconnect cast while the call is pending, so both
  interactions carry the serve before the call — the same attribution as an
  interaction the served event itself causes. The reply of every delivered
  call is outer behaviour — what the UI would get back — and is captured in
  the golden's `calls` section in delivery order (`{"suspend_logging":
  "ok"}` or `{"suspend_logging": {"error": "user_present"}}`, or
  `{"suspend_logging": {"error": {"too_many_request": 900}}}` when the
  strict fetch is rate-limited); a rejection is pinned, never a harness
  error. The section exists only when the scenario declares call events. A
  dying proxy and a call that never completes raise with named errors. A
  replay must not end in `:suspended` — the state only survives at test
  speed because the suspend poll interval shrinks to milliseconds, so a
  golden would freeze a transitional state whose real duration is minutes —
  and raises after the awaited outcomes.

  `expect_restart: true` declares a scenario that pins a crash-and-restart:
  the vehicle runs `restart: :permanent` for this replay and the harness
  asserts, before teardown, that the vehicle actually went down. It requires
  a convergence outcome in `await`. Without the declaration an unexpected
  crash stays a red test (`restart: :temporary`). A stream frame can be what
  crashes the vehicle: the poll it was delivered before is lost with the
  vehicle, and the next API event is the restarted vehicle's first.

  `expect_halt: true` declares a scenario that pins the vehicle stopping to
  poll: the terminal is an error event (`not_signed_in`, `import_complete`)
  and is served exactly once. The replay end is then not the causal barrier
  — nothing repeats — but a deterministic read of the state machine: the
  harness polls one `:sys.get_status/1` snapshot until the vehicle's fetch
  task has cleared (the `"State"` entry) and reads the pending timeouts from
  that same snapshot (gen_statem's `"Time-outs"` entry); no
  `{:state_timeout, :fetch}` among them is the halt — other timers, such as
  the position-storing timeout of an online phase, are not polls — while a
  scheduled fetch or a second serve of the terminal fails with a named error
  listing every pending timeout. `expect_halt` excludes `expect_restart` and `await`, and an
  error terminal without it stays refused. `import: true` starts the vehicle
  in import mode (`import?: true`), where `import_complete` is the declared
  end of the import and no further fetch is scheduled.

  Events are served in order by `ApiMock`; the last event repeats for any
  further fetch. The replay end is event-driven, never a wait: after the last
  event has been served, the harness waits for exactly one more serve of the
  repeating terminal event — the state machine starting that next cycle proves
  the previous cycle, including all of its persistence and publishing effects,
  has completed.

  Scenarios whose outcome fires after the last event — timer-driven results
  (drive timeout, offline charge inference), but also state transitions that
  route through `:start` and complete one fetch cycle later — declare that
  outcome in `await`, a conjunction of facts: `"state"` (the current state —
  the open states row — has this state), `"drives_closed"` (exactly n closed
  drives) and `"positions"` (exactly n position rows — names the convergence
  point of a crash-and-restart scenario, whose restart effects finish after
  the causal barrier). Further fact kinds are added by the conversion PRs
  whose scenarios first need them. The facts are re-checked on every further cycle
  of the state machine; when all of them hold, one more serve of the terminal
  event proves the outcome cycle itself completed before capture.

  `geofences` (optional) are created in the database before the replay;
  geofence detection runs against the real `TeslaMate.Locations`. A
  `create_geofence` call creates one between two serves through the
  production `Locations.create_geofence/1` — what the user does in the UI
  while the car is online, notifying the vehicle, which has applied the
  notification before the next serve; the reply is `"ok"` or the changeset errors,
  pinned in `calls`. The attrs are checked statically: only `name`,
  `latitude`, `longitude` and `radius`, a non-empty map.

  `terrain` (optional) declares what `Terrain.get_elevation/1` answers at
  exact coordinates: an elevation, optionally only after a number of lookups
  that cannot answer (`"unavailable_lookups": n` — Terrain not ready, a
  timeout). Without streaming the
  vehicle derives the shown elevation from the terrain at the shown
  position; the test terrain (`TerrainMock`) answers the declared rows for
  this replay and "no data" everywhere else, so every scenario without the
  key keeps a terrain without data. The rows are checked statically:
  `latitude`, `longitude` and `elevation` as numbers, optionally with a
  positive integer `unavailable_lookups` (`terrain!/1`).

  A `{"repair": "elevation"}` event runs one pass of the production
  `TeslaMate.Terrain.Repair` — the pass production runs at start and every
  6 hours to add the elevation that is missing from the positions of drives.
  It is delivered at the serve boundary in list order like stream, call and
  clock events, carries no serve index and cannot be the terminal; the
  vehicle takes no part in it, and it leaves no reply: the repair is pinned
  in the positions and drives it writes. The pass reads and writes the
  replay's database through the real `Log`, runs on the replay clock, so its
  window covers the scenario's dates, and looks up through the production
  `TeslaMate.Terrain` with `TerrainMock` as its SRTM dependency: the
  declared `terrain` rows answer its lookups, once the lookups at insert
  have used up their `unavailable_lookups`. It covers every drive and is
  awaited, not waited for: the repair runs its pass on start, before any
  other message, so it is over when one `:sys.get_state/1` returns, and the
  repair and Terrain are stopped before the next API event is served
  (`Characterization.Terrain`).

  A `{"repair": "close_drive"}` event runs the documented manual fix for a
  drive that was never closed, such as one a crash left open
  (`website/docs/maintenance/manually_fixing_data.mdx`): the production
  `Log.close_drive/1` closes the replay's one open drive, as the rpc line
  does with its id — no address lookup, like the rpc. It is delivered like
  the elevation repair, at the serve boundary, without serve index, reply
  or terminal; a replay without exactly one open drive raises
  (`close_open_drive/0`). `elevation` and `close_drive` are the repairs
  there are.

  `mqtt` (optional) holds the MQTT settings of the replay, each optional:
  `namespace` (`MQTT_NAMESPACE`), `discovery_prefix` and `discovery_base_url`
  (`MQTT_HOME_ASSISTANT_DISCOVERY_PREFIX` and `_URL`) are texts that change the
  topics and the device config. `mqtt.discovery` (default false) switches Home
  Assistant discovery on: the `VehicleSubscriber` is started per replay
  with the flag and `migration_delay: 0`, so the first summary migrates the
  legacy configs and publishes the device config at once. The device config
  is pinned as decoded JSON under
  `homeassistant/device/teslamate_$car/config` — device name and model
  (`HomeAssistant.device/2`, `Vehicle.format_model/1`), software version and
  the entity block. The car id is masked in payloads as in topics
  (`mask_car_id/2`): state topics, unique ids, the device identifier and the
  fallback device name carry it. The origin's `sw_version`, TeslaMate's own
  version, is pinned as `"$teslamate_version"` (`mask_version/1`), since
  every release changes it. The version to mask is read from
  `TeslaMate.Version.version/0` at replay time, so it cannot go stale.

  `seed.positions` (optional) inserts position rows for the car before the
  vehicle starts, through the production `Log.insert_position/2` — the
  state a car carries from earlier runs, which the vehicle restores into its
  first summary when it starts asleep or offline. `seed.updates` (optional)
  inserts update rows the same way, through the production `Log.Update`
  changeset — the version history `synchronize_updates/2` compares the
  first online payload against and `restore_last_known_values/2` reads the
  car version from. The keys are checked statically against the schemas
  (`seed_positions!/1`, `seed_updates!/1`); an empty list, an unknown key
  and a rejected row raise with names.

  `deps_vehicles` is `TeslaMate.Characterization.Vehicles`: production
  `Vehicles.kill/0` terminates the vehicles supervisor and with it every
  vehicle, the replay has one and the stand-in terminates that process. A
  scenario reaching the kill declares `expect_restart`.

  ## Interactions

  What the vehicle does to its neighbours without leaving a row or a topic
  is pinned in the golden's `interactions` section: the stream it connects
  (`Api.stream/3`) and disconnects (`Stream.disconnect/1`), and the kill it
  asks of the vehicles supervisor. `ApiMock` records them — its connection
  stub receives the disconnect cast and reports it, and the vehicles
  stand-in reports the kill to it — each tagged with `after_serve`, the
  collector's index of the API event served last (a snapshot's probe and
  strict serve share one index):

      "interactions": [
        {"after_serve": 1, "stream": "connect"},
        {"after_serve": 3, "stream": "disconnect"},
        {"after_serve": 11, "vehicles": "kill"}
      ]

  The section exists only when the replay recorded an interaction; a golden
  without it diverges from a replay with one, like any missing key.

  ## Logs

  What TeslaMate logs is pinned word for word in the golden's `logs` section,
  as `"[level] message"` in the order of the calls (`TeslaMate.LogMessages`).
  The section exists only when the replay logged something.

  The terminal repeats as often as the replay needs, and every cycle logs the
  same again. So a message counts once from one serve to the next, and once in
  all serves of the terminal together. An import has no serves: every message
  counts, except those on columns it does not know. Rows are parsed in
  parallel, so these have no order: they come first, sorted, once each.

  The id of a drive or a charging process is `$id`, the directory of an import
  `$directory`, and the circuit breaker of the terrain has production's name.

  ## Clock

  The vehicle runs on the replay's clock (`TeslaMate.Characterization.Clock`
  through `deps_clock`), never on wall-clock time: `utc_now/0` strictly
  increases with every API serve — by at least one millisecond, or to the
  payload's `drive_state.timestamp` (the field the vehicle dates rows with)
  when that lies further ahead — advanced at the serve boundary before the
  vehicle processes the payload, so the vehicle's view and the clock agree
  causally. A serve without a payload time (asleep, offline, errors) still
  ticks: in production time always passes between two fetches, and a state
  row starting and ending at the same instant would swallow a `since`
  transition. Stream frames advance the clock to their `time` by `max`, so
  older payloads and backdated stale frames never move it back. The replay
  starts at the scenario's smallest payload time, and 30 s earlier if it starts
  with an answer without a time: the car was asleep, offline or online before
  its data arrives.
  Distance is real (`diff_seconds/2` in seconds: three idle minutes are
  three minutes of payload time), intervals stay collapsed to milliseconds
  like the test clock, so polls stay fast. The golden's `polls` section holds
  them as the vehicle set them, with what it asked for: `"15 s: vehicle_data"`
  or, 10 minutes later, first for the state and then for the data,
  `"10 min: state, vehicle_data"`. Asking for the data can keep a car awake. The
  first poll follows no interval, nor does one that `resume_logging` starts at
  once. The last one is the one after the last event.

  An answer takes less time than the shortest interval: while a poll waits for
  it, no timer the vehicle sets elapses (`Clock.hold_timers/0`). A slower
  answer, during which the next poll falls due and is dropped, is not replayed.

  A poll that runs while `suspend_logging` succeeds is not the vehicle's any
  more. It gets the payload of the strict fetch, or the error that
  `"running_poll": {"error": <reason>}` next to the call declares.

  A `{"clock": <epoch ms>}` event lets time pass without a payload — a
  drive timeout during radio silence, an idle suspend. It is delivered at
  the serve boundary in list order like stream and call events, carries no
  serve index, may not step backwards and cannot be the terminal. Every
  time the vehicle derives from its clock is therefore deterministic and
  pinned as a value — the `since` topic included; only Log's own
  timestamps (`inserted_at`, `updated_at`) stay masked.

  ## CSV import scenarios

  A scenario with the key `csv_import` replays the CSV import instead of an
  event list (`TeslaMate.Characterization.Import`):

      {
        "description": "...",
        "csv_import": {"directory": "08_resilient", "timezone": "Etc/UTC"}
      }

  `directory` names a subdirectory of `test/fixtures/import`, the directory
  that also holds the CSV files of the import tests; `timezone` is the local
  time zone the run reads the rows in — exactly what the user gives the
  import.

  `inject` (optional) names a fault the harness injects, a closed set:
  `"car_insert_error"` installs a trigger that makes inserting a car raise
  (`characterization: injected fault`), so the import process crashes at a
  fixed point — when it creates the car, before any vehicle runs — with a
  fixed reason, whatever the data. The import calls its neighbours by
  module name (`Vehicles`, `Log`, `Checkpoint`), so there is no process to
  stand in for as `Characterization.Vehicles` does for the vehicle; the
  database is the seam the harness controls. The trigger lives in the
  test's sandbox transaction and is dropped after each replay. It exists for
  the crash self-test, which must not depend on a data bug that a fix
  removes.

  `seed` (optional) inserts TeslaMate's own data before the import, through
  the same database seam:

      "seed": {
        "car": {"eid": 42, "vid": 1111111111, "vin": "1YYSA1YYYFF08YYYY"},
        "states": [{"state": "online", "start_date": "2018-01-01T10:30:00Z"}]
      }

  `car` is the car TeslaMate already logs, inserted through the production
  `Log.create_car/1`; `states` the states it logged for it, a non-empty
  list inserted through the production `Log.State` changeset. The import
  takes the earliest of them as its `date_limit` and imports only rows
  before it. Both are required, their keys are checked statically against
  the schemas (`Import.scenario!/1`), and a row the changeset rejects
  raises with names. The seed only reaches the import through the car of
  its run, which `Vehicles.create_or_update/1` matches by vin, vid or eid:
  a run that names another car or none raises after the replay
  (`Import.assert_seeded_car!/2`). Nothing else is allowed in an import
  scenario.

  The replay runs the production `TeslaMate.Import`: started with
  `directory:` under a one_for_one supervisor with OTP's default restart
  intensity, like `TeslaMate.Supervisor`, then `Import.run(tz)`. It reaches
  the vehicle through the real path — `CSV`, `RowValidator`, `LineParser`,
  `FakeApi`, a `Vehicle` in import mode — with production's dependencies,
  except where the test environment substitutes them for every test: the
  vehicle's terrain lookups go to `TerrainMock` (no data), its clock is the
  test clock, and `Repair.trigger_run/0` casts to an address repair that is
  not running, so the drives carry no addresses.

  The end is event-driven: the replay listens on the import's status
  broadcast (`Import.subscribe/0`, the UI's channel) and ends at the first
  status in a final state, `complete` or `error`, or when the import process
  goes down. A crashed import is restarted by its supervisor; the restarted
  process restores the interrupted run in its init and nothing starts a run
  again, so its status is the outcome. The import process is monitored
  before the run call, so a crash right after the reply keeps its reason.
  Before the capture, the import is stopped and every process it started
  that writes or holds a registered name — the vehicle, its fetch tasks,
  the FakeApi, all carrying the import's registered name among their
  `$ancestors` (a process started through proc_lib records a registered
  parent by its name, and the vehicle's fetch tasks inherit it) — is
  awaited down: no writer outlives the capture, and no registered name
  outlives the replay. The workers of the import's `Task.async_stream`
  carry neither its name nor its pid and are not awaited; they only parse
  rows, write nothing and register no name.

  The golden holds two sections. `database` dumps the vehicle tables and the
  import's own: `import_runs`, `import_file_checkpoints`,
  `import_rejections`. `import` pins the outcome:

      "import": {
        "run": "ok",
        "status": {"state": "complete", "message": null, "files": [...],
                   "rejected_rows": 1, "rejection_examples": [...], ...},
        "crash": {"reason": {...}}
      }

  `run` is the reply of `Import.run/1`; `status` the final `Import.Status`
  with every field, a file by its name instead of its path — after a crash,
  the status of the restarted import; `crash` the exit of the import
  process with its reason, null without one. A crash is pinned in the
  golden, which makes a separate declaration like `expect_restart`
  redundant: an unexpected crash diverges from a golden without it, as any
  other outcome. A supervisor that gives up after a crash loop fails the
  replay: in production it takes `TeslaMate.Supervisor` down, which is
  outside the replay. Error and exit reasons are canonical
  (`Import.canonical_reason/1`), a closed set: an atom as its name, an
  exception as module and message, an exception carrying a stacktrace — the
  exit reason of a process that raised — with the stacktrace omitted, since
  its line numbers move with every edit of the code it passes through. Any
  other reason raises: a pid or a reference in it would make the golden
  differ from run to run.

  Normalisation follows the other kinds: ids become row labels, the import's
  car is `"$car"` (the car of its run), `inserted_at` and `updated_at` are
  masked, and the double-run diff masks what derives from the wall clock —
  the import's `completed_at`. Two values are masked deterministically, since
  the double-run diff cannot catch them reliably: the car's `eid`, a random
  number `LineParser` draws per row, and the run's `source_key`, a hash of
  the absolute directory path, pinned as `"$source_key"` when it is the hash
  of the scenario's directory. There is no `mqtt` section: production starts
  no MQTT publisher in import mode.

  The dependency runs one way: `Import.replay/1` runs the import and returns
  its car, its source key and the canonical outcome; the harness dumps and
  normalises the database as for the other kinds.

  ## Recording

  `CHARACTERIZATION_RECORD` accepts these forms — bare values are the closed
  set of modes; identifiers always carry the `only:` prefix and are
  tree-scoped (`only:<name>` for content, `only:selftest/<name>` for
  machinery evidence), so neither a scenario named `all.json` nor a basename
  shared across the trees can collide:

    * `1` / `true` — record scenarios that have no golden yet; existing
      goldens are compared — a record run never reports green for something
      it did not check
    * `all` — re-record every golden (declared replacement of approved files)
    * `only:<name>` / `only:selftest/<name>` — re-record exactly that golden

  A checked-in golden is an approved artifact: no tool step replaces it
  outside the operator's declared intent.

  State × mode, complete:

  | pairing state           | compare (off)             | `1`/`true`             | `all`     | `only:` match / others  |
  |-------------------------|---------------------------|------------------------|-----------|-------------------------|
  | scenario + golden       | compare                   | compare                | re-record | re-record / compare     |
  | scenario without golden | fail with the record hint | record                 | record    | record / fail with hint |
  | golden without scenario | orphan suite test fails in every mode                                                    |
  | `only:` without a match | suite test fails: the declared target must exist, or nothing would be recorded silently |
  | both directories empty  | never empty-green: the self-test scenarios always run                                    |

  ## Invariants — each names its check

    * Scenario without golden: comparison fails with the record instruction;
      never green (`run/1`).
    * Golden without scenario: the orphan suite test fails and lists it — a
      dead expectation must not rest silently (`orphans/0`).
    * The suite is never empty-green: the self-test scenarios always run.
    * Unknown `CHARACTERIZATION_RECORD` values raise instead of silently
      selecting a mode (`record_mode/1`).
    * Effect-neutrality under terminal repetition — enforced at record time by
      the double-run diff: recording replays twice and refuses any golden in
      which a whole table or topic collapses to ``"<volatile>"``, or which
      holds ``"<volatile>"`` at any depth of the `import` section, since
      nothing there derives from the wall clock (`refuse_unstable!/2`).
    * Values that differ between the two record runs (wall-clock derived) are
      masked as ``"<volatile>"``; comparison accepts masked positions only.
    * Goldens contain only canonical representations: JSON object/array
      payloads are stored decoded and compared structurally (encoded map key
      order is not portable across runtimes), their numbers as the payload's
      tokens — the notation is pinned, "-5.38e-4" is not "-0.000538"
      (`JsonNumber`, `read_golden/1`); golden files are written with sorted
      keys, byte-identical no matter which machine records them.
    * The vehicle runs `restart: :temporary`: an unexpected crash fails the
      replay instead of being retried invisibly by the supervisor.
    * A declared crash names its check: with `expect_restart` the initial
      vehicle process is monitored and the replay fails before teardown
      unless it actually went down; a declaration without an `await`
      convergence outcome raises (`replay/2`, `expect_restart?/1`).
    * A mismatch on a dated row names the scenario event whose cycle created
      it — the last timed event (payload timestamp, clock value or stream
      time) at or before the row's date, with the distance in milliseconds
      when the date lies between events; an `end_date` divergence names the
      closing event as well, rows dated before the first event are called
      out as seed or clock-dated (`mismatch_message/4`, `attribute_date/2`).
    * Interactions are captured, not flushed: stream connect and disconnect
      and the supervisor kill land in the golden with their serve index
      (`ApiMock.record_interaction/2`, `ApiMock.interactions/1`,
      `canonical_interaction/1`); a golden recorded without the section
      diverges from a replay that records one (`diff/2`).
    * Seed misuse raises with names: an empty list, an unknown section or
      field, or a row the changeset rejects (`seed_positions!/1`,
      `seed_updates!/1`, `create_seed/2`).
    * A declared halt names its check: with `expect_halt` the terminal error
      event is served once, the fetch task must clear and the state machine
      must hold no fetch timeout (`assert_halt!/3`); a second serve or a
      scheduled fetch fails with the full timeout list, and the declaration
      refuses `expect_restart`, `await` and a non-error terminal
      (`expect_halt?/1`, `build_events/1`).
    * Stream deliveries never touch the terminal execution counter: serve
      indices are assigned to API events only (`index_events/1`), so the
      causal barrier and the vacuity probe stay anchored to the terminal
      API event.
    * Stream misuse raises with named errors: an event before the stream is
      connected (`ApiMock.deliver_stream/2`), an unsupported control
      (`stream_control!/1`), a scenario ending in a stream or call event
      (`build_events/1`).
    * No wall-clock wait at the stream seam: a reconnecting control is
      answered from the proxy loop and its `DOWN` comes from the exiting
      connection stub, never from the handler's one-second timeout
      (`ApiMock.await_proxy/6`, `ApiMock.connect_stream/3`).
    * Interactions cast before a serve are recorded before it: the stub is
      synced at every serve boundary and at a call's completion, so a
      disconnect carries the serve it followed (`ApiMock.sync_stream/1`).
    * Call events count nothing twice: the strict fetch inside the call
      handler is served through the regular exec path
      (`ApiMock.await_call_outcome/4`); an unsupported call raises
      (`call_event!/1`), as do settings attrs naming `enabled`, an unknown
      field or nothing at all (`settings_call!/1`), as do geofence attrs
      naming an unknown field or nothing at all (`geofence_call!/1`); every
      reply — acceptance
      or rejection — is captured in the golden's `calls` section (`ApiMock.calls/1`,
      `replay/2`), while a dying or never-completing call raises instead
      of hanging (`ApiMock.await_call_outcome/4`).
    * The barrier proves two processed fetch cycles: a terminal whose two
      serves are a probe followed by a strict fetch raises
      (`two_call_cycle?/2`, `replay/2`). The pair is treated as one cycle;
      the reachable error-fallback probe is the one two-fetch shape this
      over-approximates — its result is discarded as incomplete, so the
      terminal is equally unprocessed at capture, it fails loudly, and the
      remedy is the same settling event. A scenario cannot end in an error
      event, which is never repeat-neutral (`build_events/1`).
    * A repair pass is complete before the next serve: the delivery returns
      only once the repair has handled its pass, the first thing it does,
      and the repair and Terrain are stopped (`Characterization.Terrain`);
      a pass that never completes raises with a named timeout
      (`ApiMock.await_proxy/6`), an unsupported repair raises
      (`repair_event!/1`), and a close_drive repair without exactly one
      open drive raises (`close_open_drive/0`).
    * A replay that ends in `:suspended` raises after the awaited outcomes,
      and a barrier starved by the suspend poll interval names the state
      instead of timing out opaquely (`replay/2`, `await_serve/4`).
    * An awaited outcome that never materialises fails within a real deadline,
      reporting every declared fact with its actual value — it can never
      silently shorten the golden (`wait_outcomes/4`).
    * An await must guard something: recording refuses an await already fully
      satisfied at the barrier — evaluated race-free at the second serve of
      the terminal event, where the blocked fetch task freezes the state
      machine (`replay/2`).
    * After the awaited facts hold, one further serve of the terminal event
      proves the outcome cycle completed — the termination itself is the
      check (`wait_outcomes/4`).
    * `"state"` uses current-state semantics: the open states row must carry
      the declared state, not any historical row (`outcome_met?/2`).
    * The clock strictly increases with every serve: each API serve moves
      it by at least one millisecond or to the payload's time
      (`Clock.serve/1`), a clock event before any time the scenario has
      already reached raises statically (`check_clock_monotonic!/1`), a
      scenario cannot end in a clock event (`build_events/1`); the
      double-run diff proves the clock value at capture is deterministic.
    * An import scenario takes only `description`, `csv_import`, which
      names a directory under `test/fixtures/import` and a time zone, an
      `inject` of the closed set and a `seed` of a car and its states;
      anything else raises (`Import.scenario!/1`).
    * A seed reaches the import or fails the replay: a seed row the
      changeset rejects raises, and so does a run whose car is not the
      seeded one (`Import.insert_seed/1`, `Import.assert_seeded_car!/2`).
    * An import crash is never lost: the import is monitored before the run
      call, its exit is pinned in `crash`, and an exit after the status
      was read fails the replay (`Import.settle/3`,
      `Import.assert_up!/2`); an import without a final status fails
      within a real deadline.
    * No process an import started that writes or holds a registered name
      outlives the capture: each is awaited down after the import is
      stopped, one that stays up fails with its process info
      (`Import.await_descendants_down/1`).

  ## Limits — explicitly unenforced

    * Effect-neutrality is checked at record time and probabilistically (two
      coinciding runs); compare time relies on the recorded window.
    * Cross-topic MQTT publish order is concurrent by design
      (`Task.async_stream(ordered: false)`); goldens hold per-topic ordered
      sequences with consecutive duplicates collapsed.
    * With an active stream the vehicle's suspend settings are hardcoded to
      {3, 10} minutes and scenario suspend guards are dead. On the replay
      clock that window is payload time, not a wall-clock race: a parked
      streaming vehicle suspends exactly when its payloads are three minutes
      apart, and stays online otherwise.
    * An event that leads to no poll is only replayed with a poll in flight,
      unless an event that leads to one follows in the same pause (see
      `"between_polls"` above).
    * An import mismatch names no event: the scenario has no event list, the
      message gives the path and both values.
    * The vehicle's position-storing timer runs on wall-clock time (five
      minutes): an import replay ends long before it fires, a long import in
      production does not.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised: 1, stop_supervised: 1]

  alias TeslaMate.Mqtt.PubSub.VehicleSubscriber
  alias TeslaMate.Vehicles.Vehicle
  alias TeslaMate.Characterization.{Clock, Import, JsonNumber}
  alias TeslaMate.{Locations, Log, LogMessages, Repo}

  require Ecto.Query

  @fixtures_dir Path.expand("../fixtures/characterization", __DIR__)
  @volatile "<volatile>"

  # The events that are no answer of the API.
  @deliveries [
    :stream_delivery,
    :call_delivery,
    :clock_delivery,
    :repair_delivery,
    :between_polls
  ]

  @db_tables ~w(cars car_settings states positions drives charging_processes charges updates
                addresses geofences)

  # An import scenario captures the import's own tables next to them.
  @import_tables ~w(import_runs import_file_checkpoints import_rejections)

  @singular %{
    "import_runs" => "import_run",
    "import_file_checkpoints" => "import_file_checkpoint",
    "import_rejections" => "import_rejection",
    "cars" => "car",
    "car_settings" => "car_setting",
    "states" => "state",
    "positions" => "position",
    "drives" => "drive",
    "charging_processes" => "charging_process",
    "charges" => "charge",
    "updates" => "update",
    "addresses" => "address",
    "geofences" => "geofence"
  }

  # Wall-clock columns with second granularity: a double-run diff can miss
  # them when both runs fall into the same second, so they are always masked.
  @always_volatile_columns ~w(inserted_at updated_at)

  ## Discovery: place is class, pairing is the shared basename

  defmodule Pair do
    @moduledoc false
    defstruct [:name, :scenario_path, :golden_path, :golden_exists?, :selftest?]
  end

  def pairs do
    content_pairs() ++ selftest_pairs()
  end

  def orphans do
    orphaned_goldens(scenarios_dir(), goldens_dir()) ++
      orphaned_goldens(selftest_scenarios_dir(), selftest_goldens_dir())
  end

  defp content_pairs, do: tree_pairs(scenarios_dir(), goldens_dir(), false)
  defp selftest_pairs, do: tree_pairs(selftest_scenarios_dir(), selftest_goldens_dir(), true)

  defp tree_pairs(scenarios_dir, goldens_dir, selftest?) do
    scenarios_dir
    |> list_json()
    |> Enum.map(fn name ->
      golden = Path.join(goldens_dir, name)

      %Pair{
        name: Path.basename(name, ".json"),
        scenario_path: Path.join(scenarios_dir, name),
        golden_path: golden,
        golden_exists?: File.exists?(golden),
        selftest?: selftest?
      }
    end)
  end

  defp orphaned_goldens(scenarios_dir, goldens_dir) do
    scenarios = list_json(scenarios_dir)

    goldens_dir
    |> list_json()
    |> Enum.reject(&(&1 in scenarios))
    |> Enum.map(&Path.join(goldens_dir, &1))
  end

  defp list_json(dir),
    do: dir |> Path.join("*.json") |> Path.wildcard() |> Enum.map(&Path.basename/1) |> Enum.sort()

  defp scenarios_dir, do: Path.join(@fixtures_dir, "scenarios")
  defp goldens_dir, do: Path.join(@fixtures_dir, "goldens")
  defp selftest_scenarios_dir, do: Path.join([@fixtures_dir, "selftest", "scenarios"])
  defp selftest_goldens_dir, do: Path.join([@fixtures_dir, "selftest", "goldens"])

  ## Record mode: bare values are modes, identifiers carry the only: prefix

  def record_mode(nil), do: :off
  def record_mode(""), do: :off
  def record_mode("0"), do: :off
  def record_mode("false"), do: :off
  def record_mode(value) when value in ~w(1 true), do: :missing
  def record_mode("all"), do: :all

  # only: is tree-scoped: the same basename may exist as content scenario and
  # as self-test, so the identifier carries the tree — bare for content,
  # selftest/ prefixed for machinery evidence.
  def record_mode("only:selftest/" <> name) when name != "", do: {:only, {:selftest, name}}
  def record_mode("only:selftest/"), do: raise_record_mode("only:selftest/")
  def record_mode("only:" <> name) when name != "", do: {:only, {:content, name}}

  def record_mode(other), do: raise_record_mode(other)

  defp raise_record_mode(other) do
    raise ArgumentError,
          "unknown CHARACTERIZATION_RECORD value #{inspect(other)} — use 1/true " <>
            "(record missing), all (re-record everything), only:<name> or only:selftest/<name>"
  end

  def run(%Pair{} = pair) do
    # Existence is re-derived at run time: pairs are enumerated at test
    # definition, but a record run may have created the golden since.
    pair = %Pair{pair | golden_exists?: File.exists?(pair.golden_path)}
    mode = record_mode(System.get_env("CHARACTERIZATION_RECORD"))

    case mode do
      :off ->
        compare(pair)

      :missing ->
        if pair.golden_exists?,
          do: compare(pair),
          else: record(pair)

      :all ->
        record(pair)

      {:only, {:selftest, name}} ->
        if pair.selftest? and name == pair.name, do: record(pair), else: compare(pair)

      {:only, {:content, name}} ->
        if not pair.selftest? and name == pair.name, do: record(pair), else: compare(pair)
    end
  end

  defp record(%Pair{} = pair) do
    input = read_scenario(pair)

    first = replay(input, :record_1)
    reset_db()
    second = replay(input, :record_2)
    golden = mask_volatile(first, second)
    :ok = refuse_unstable!(golden, pair.name)

    File.mkdir_p!(Path.dirname(pair.golden_path))
    File.write!(pair.golden_path, encode_golden(golden))
    IO.puts("recorded #{pair.name}")
  end

  # A whole table or topic that differs between the two record runs is not
  # repeat-neutral. The import section derives nothing from the wall clock,
  # so a difference at any depth in it is one, too.
  @doc false
  def refuse_unstable!(golden, name) do
    for {section, kind} <- [{"database", "table"}, {"mqtt", "topic"}],
        {key, value} <- Map.get(golden, section, %{}),
        value == @volatile do
      raise "#{kind} #{key} differs structurally between the two record runs — " <>
              "the scenario is not repeat-neutral (see moduledoc); refusing to record " <>
              "a fully masked golden for #{name}"
    end

    case volatile_paths(Map.get(golden, "import", %{}), "import") do
      [] ->
        :ok

      paths ->
        raise "#{Enum.join(paths, ", ")} differs between the two record runs — the import " <>
                "outcome derives nothing from the wall clock, so the scenario is not " <>
                "repeat-neutral (see moduledoc); refusing to record #{name}"
    end
  end

  defp volatile_paths(@volatile, path), do: [path]

  defp volatile_paths(map, path) when is_map(map) and not is_struct(map) do
    map
    |> Enum.sort()
    |> Enum.flat_map(fn {key, value} -> volatile_paths(value, "#{path}.#{key}") end)
  end

  defp volatile_paths(list, path) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> volatile_paths(value, "#{path}[#{index}]") end)
  end

  defp volatile_paths(_value, _path), do: []

  # Machinery-test seam: the vacuity refusal is exercised against a synthetic
  # pair outside the fixture trees, so the record path must be reachable
  # without the mode environment.
  @doc false
  def record_pair(%Pair{} = pair), do: record(pair)

  defp compare(%Pair{} = pair) do
    assert pair.golden_exists?,
           "missing golden for #{pair.name} — " <>
             "record it with CHARACTERIZATION_RECORD=#{only_target(pair)} mix test"

    input = read_scenario(pair)
    expected = pair.golden_path |> File.read!() |> read_golden()
    actual = replay(input, :compare)
    assert_equivalent(expected, actual, pair.name, input)
  end

  def only_target(%Pair{selftest?: true, name: name}), do: "only:selftest/#{name}"
  def only_target(%Pair{name: name}), do: "only:#{name}"

  # Suite-level check for the declared-intent invariant: a well-formed
  # only: value whose target does not exist would compare everything, record
  # nothing and report nothing — the declared intent would fizzle silently.
  def only_target_error do
    case record_mode(System.get_env("CHARACTERIZATION_RECORD")) do
      {:only, {tree, name}} ->
        exists? =
          Enum.any?(pairs(), fn pair ->
            pair.name == name and pair.selftest? == (tree == :selftest)
          end)

        unless exists? do
          "CHARACTERIZATION_RECORD targets #{tree_label(tree)}#{name}, " <>
            "but no such scenario exists — nothing would be recorded"
        end

      _ ->
        nil
    end
  end

  defp tree_label(:selftest), do: "selftest/"
  defp tree_label(:content), do: ""

  defp read_scenario(%Pair{scenario_path: path}), do: path |> File.read!() |> Jason.decode!()

  # The numbers of the MQTT section are payload numbers and are read as the
  # tokens the golden holds, like the captured payloads (`canonical_payload/1`);
  # every other section keeps its decoded values.
  @doc false
  def read_golden(json) do
    golden = Jason.decode!(json)

    case golden do
      %{"mqtt" => _mqtt} ->
        {:ok, %{"mqtt" => mqtt}} = JsonNumber.decode(json)
        %{golden | "mqtt" => mqtt}

      other ->
        other
    end
  end

  @doc false
  def encode_golden(golden), do: Jason.encode!(canonical_order(golden), pretty: true) <> "\n"

  ## Replay

  # The logs section exists only when the replay logged something: the diff
  # unions the keys of both sides.
  defp replay(input, run_id) do
    {capture, logs} = LogMessages.capture(&replay(input, run_id, &1))
    if logs == [], do: capture, else: Map.put(capture, "logs", canonical_logs(logs, input))
  end

  @import_directory ~r{'/\S*/fixtures/import/\w+/}
  @circuit_breaker ~r/(Installing circuit-breaker )\S+ /
  @row_id ~r/\b(drive|charging process) (#?)\d+/

  defp canonical_logs(logs, input) do
    logs
    |> Enum.map(fn message ->
      message
      |> String.replace(@row_id, "\\1 \\2$id")
      |> String.replace(@import_directory, "'$directory/")
      |> String.replace(@circuit_breaker, "\\1TeslaMate.Terrain ")
    end)
    |> unordered_first(input)
  end

  # An import parses the rows of a file in parallel.
  defp unordered_first(logs, %{"csv_import" => _}) do
    {of_parsers, others} = Enum.split_with(logs, &(&1 =~ "Unhandled import column: "))
    (of_parsers |> Enum.uniq() |> Enum.sort()) ++ others
  end

  defp unordered_first(logs, _input), do: logs

  defp replay(%{"csv_import" => _} = input, _run_id, _log) do
    %{car_id: car_id, source_key: source_key, outcome: outcome} = Import.replay(input)

    database =
      car_id
      |> dump_db(@db_tables ++ @import_tables)
      |> mask_import_values(source_key)

    %{"database" => database, "import" => outcome}
  end

  defp replay(input, run_id, log) do
    car = create_car(input)
    create_geofences(input)
    declare_terrain(input)
    create_seed(input, car)
    events = build_events(input)
    {indexed, total} = index_events(events)
    Clock.reset(initial_clock(input))
    await = Map.get(input, "await", %{})
    expect_restart? = expect_restart?(input)
    expect_halt? = expect_halt?(input)
    collector = self()
    vacuity = :counters.new(1, [])

    # The serve boundary is the race-free probe point for vacuity: the vehicle
    # runs exactly one fetch task at a time, so while the terminal closure's
    # second execution (the causal barrier) runs inside ApiMock, the database
    # is causally frozen — all declared events processed, no repeat effects
    # yet. The facts are sampled there; the verdict is raised later at the
    # collector — never in the closure, a raise in handle_call would tear
    # down the vehicle's fetch task.
    wrap = fn result, index ->
      fn action ->
        Clock.serve(payload_time(result))
        LogMessages.mark(log, index)
        send(collector, {:api_event_served, index, action})

        if index == total do
          :counters.add(vacuity, 1, 1)

          if :counters.get(vacuity, 1) == 2 and await != %{} do
            send(collector, {:awaits_vacuous?, Enum.all?(await, &outcome_met?(&1, car))})
          end
        end

        result
      end
    end

    # The :snapshot tag stays outside the closure: ApiMock recognises it on
    # the event itself and serves probe and data fetch from one execution.
    # Deliveries carry no serve index.
    wrapped =
      Enum.flat_map(indexed, fn
        {:between_polls, deliveries} ->
          [{:between_polls, Enum.flat_map(deliveries, &wrap_delivery/1)}]

        {tag, _} = delivery when tag in @deliveries ->
          wrap_delivery(delivery)

        {:api, index, {:requested_by, action, result}} ->
          [{action, {:indexed, index, wrap.(result, index)}}]

        {:api, index, {:snapshot, result}} ->
          [{:snapshot, {:indexed, index, wrap.(result, index)}}]

        {:api, index, result} ->
          [{:indexed, index, wrap.(result, index)}]
      end)

    # Registered names are unique per replay, never reused across tests:
    # identity is structural, so a terminating straggler of a previous test
    # can never overlap the next one under a valid name.
    instance = :"#{run_id}_#{System.unique_integer([:positive])}"

    api = :"characterization_api_#{instance}"
    settings = :"characterization_settings_#{instance}"
    vehicles = :"characterization_vehicles_#{instance}"
    publisher = :"characterization_publisher_#{instance}"
    vehicle = :"characterization_vehicle_#{instance}"

    children = [
      {ApiMock,
       name: api,
       events: wrapped,
       pid: collector,
       vehicle: vehicle,
       expect_restart: expect_restart?},
      {SettingsMock, name: settings, pid: collector},
      {__MODULE__.Vehicles, name: vehicles, pid: collector, vehicle: vehicle, api: api},
      {MqttPublisherMock, name: publisher, pid: collector}
    ]

    for child <- children do
      {:ok, _} = start_supervised(with_run_id(child, instance))
    end

    # Home Assistant discovery is a per-scenario switch: the subscriber is
    # started per replay anyway, so the option goes into its start options.
    # migration_delay: 0 — the first discovery publish migrates legacy
    # configs and sleeps that long before the device config, which must land
    # before teardown.
    {:ok, subscriber} =
      start_supervised(
        {VehicleSubscriber,
         [
           car_id: car.id,
           deps_publisher: {MqttPublisherMock, publisher},
           discovery: discovery?(input),
           migration_delay: 0
         ] ++ mqtt_texts(input)}
      )

    vehicle_spec =
      {Vehicle,
       name: vehicle,
       car: car,
       deps_api: {ApiMock, api},
       deps_settings: {SettingsMock, settings},
       deps_vehicles: {__MODULE__.Vehicles, vehicles},
       deps_locations: Locations,
       deps_clock: Clock,
       import?: import?(input)}
      |> Supervisor.child_spec(
        id: {Vehicle, instance},
        restart: if(expect_restart?, do: :permanent, else: :temporary)
      )

    {:ok, vehicle_pid} = start_supervised(vehicle_spec)
    crash_monitor = if expect_restart?, do: Process.monitor(vehicle_pid)

    # A raise below leaves the vehicle to the test's teardown: suspended
    # first, it is not killed inside a query (see the suspend after it).
    try do
      first = await_serve(total, vehicle, "initial serve", input["description"])

      if expect_halt? do
        assert_halt!(vehicle, total, input["description"])
      else
        # Causal barrier, not a wait: the terminal event repeats, so its next
        # serve proves the state machine finished the previous cycle — including
        # every persistence and publishing effect — and started the next one.
        second = await_serve(total, vehicle, "causal barrier", input["description"])

        if two_call_cycle?(first, second) do
          raise "the terminal event was reached through a two-call cycle — both barrier " <>
                  "serves came from the probe and strict fetch of one fetch, which proves " <>
                  "nothing; add a settling API event (#{input["description"]})"
        end

        if run_id != :compare and await != %{} do
          assert_receive {:awaits_vacuous?, vacuous?}, 5_000

          if vacuous? do
            raise "await #{inspect(await)} is already fully satisfied at the barrier — " <>
                    "it guards nothing; drop it or extend the scenario (#{input["description"]})"
          end
        end

        await_outcomes(await, car, input["description"])
      end
    rescue
      error ->
        quiesce(vehicle)
        reraise error, __STACKTRACE__
    end

    # The barrier's repeated terminal is still being processed, and
    # processing a poll reads the database (the geofence of the shown
    # position). Suspended, the vehicle sits between two events, so neither
    # the teardown nor a raise below kills it inside a query — which would
    # take the sandbox connection down with it.
    :ok = :sys.suspend(vehicle)

    # A replay must not end in :suspended: the state only exists because the
    # test env shrinks the suspend poll interval to milliseconds — a golden
    # captured there would freeze a transitional state whose real duration
    # is minutes. Resume or sleep the scenario instead.
    case vehicle_state(vehicle) do
      {:suspended, _} ->
        raise "the replay ends in :suspended — resume or sleep the scenario instead " <>
                "(#{input["description"]})"

      _ ->
        :ok
    end

    if expect_restart? do
      # Asserted before teardown, so a shutdown DOWN cannot satisfy it.
      assert_receive {:DOWN, ^crash_monitor, :process, _pid, _reason},
                     5_000,
                     "expect_restart is declared but the vehicle never went down — " <>
                       "drop the declaration (#{input["description"]})"
    end

    :ok = stop_supervised(vehicle_spec.id)
    :sys.get_state(subscriber)
    :ok = stop_supervised(:"#{VehicleSubscriber}#{car.id}")

    mqtt = drain_mqtt(%{}, car)
    flush_notifications()

    capture = %{
      "database" => dump_db(car.id, @db_tables),
      "mqtt" => mqtt,
      "polls" => polls(ApiMock.polls(api), total, expect_halt?)
    }

    # The calls section exists only for scenarios that declare call events:
    # the diff unions the keys of both sides, so an always-present section
    # would break every golden recorded without one.
    capture =
      if events |> single_events() |> Enum.any?(&match?({:call_delivery, _}, &1)) do
        Map.put(capture, "calls", Enum.map(ApiMock.calls(api), &canonical_call/1))
      else
        capture
      end

    # The interactions section exists only when the replay recorded one:
    # same key-union rule as calls.
    case ApiMock.interactions(api) do
      [] ->
        capture

      interactions ->
        Map.put(capture, "interactions", Enum.map(interactions, &canonical_interaction/1))
    end
  end

  # Up to the causal barrier, the second serve of the terminal event, which is
  # the poll after the last event was processed. A halted vehicle polls once
  # more at most, which nothing waits for.
  defp polls(polls, total, expect_halt?) do
    {before, [last | later]} = Enum.split_while(polls, &(&1.served != total))
    later = if expect_halt?, do: [], else: Enum.take(later, 1)
    Enum.map(before ++ [last | later], &canonical_poll/1)
  end

  @asks %{get_vehicle: "state", get_vehicle_with_state: "vehicle_data"}

  defp canonical_poll(%{interval: interval, asks: asks}) do
    asks = Enum.map_join(asks, ", ", &Map.fetch!(@asks, &1))
    if interval, do: "#{interval}: #{asks}", else: asks
  end

  defp quiesce(vehicle) do
    :sys.suspend(vehicle)
  catch
    :exit, _not_running -> :ok
  end

  defp canonical_interaction({after_serve, {:stream, action}}),
    do: %{"after_serve" => after_serve, "stream" => Atom.to_string(action)}

  defp canonical_interaction({after_serve, {:vehicles, :kill}}),
    do: %{"after_serve" => after_serve, "vehicles" => "kill"}

  defp canonical_call({call, :ok}), do: %{Atom.to_string(call) => "ok"}

  defp canonical_call({:summary, %Vehicle.Summary{} = summary}) do
    canonical =
      summary
      |> Map.from_struct()
      |> Map.put(:car, "$car")
      |> Map.update!(:geofence, &canonical_geofence/1)
      |> Jason.encode!()
      |> Jason.decode!()

    %{"summary" => canonical}
  end

  defp canonical_call({call, {:error, reason}}) when is_atom(reason),
    do: %{Atom.to_string(call) => %{"error" => Atom.to_string(reason)}}

  # The rate-limit rejection of the manual suspend carries the retry-after
  # seconds (fetch_strict/2); pinned in the scenario's own error form.
  defp canonical_call({call, {:error, {:too_many_request, retry_after}}}),
    do: %{Atom.to_string(call) => %{"error" => %{"too_many_request" => retry_after}}}

  defp canonical_call({call, {:error, %Ecto.Changeset{} = changeset}}) do
    errors = Ecto.Changeset.traverse_errors(changeset, fn {msg, _opts} -> msg end)

    %{
      Atom.to_string(call) => %{
        "error" => Map.new(errors, fn {k, v} -> {Atom.to_string(k), v} end)
      }
    }
  end

  defp canonical_geofence(nil), do: nil
  defp canonical_geofence(%Locations.GeoFence{name: name}), do: name

  defp with_run_id({module, _opts} = child, run_id) do
    Supervisor.child_spec(child, id: {module, run_id})
  end

  defp create_car(input) do
    car_attrs = atomize_keys!(Map.fetch!(input, "car"), ~s(fixture section "car"))

    car =
      case Log.create_car(car_attrs) do
        {:ok, car} -> car
        {:error, changeset} -> raise "fixture car rejected: #{inspect(changeset.errors)}"
      end

    settings_attrs =
      atomize_keys!(Map.get(input, "settings", %{}), ~s(fixture section "settings"))

    car = Repo.preload(car, :settings)

    settings =
      case car.settings |> Ecto.Changeset.change(settings_attrs) |> Repo.update() do
        {:ok, settings} -> settings
        {:error, changeset} -> raise "fixture settings rejected: #{inspect(changeset.errors)}"
      end

    %{car | settings: settings}
  end

  defp atomize_keys!(map, context) do
    Map.new(map, fn {key, value} -> {atom!(key, context), value} end)
  end

  defp atom!(key, context) do
    String.to_existing_atom(key)
  rescue
    ArgumentError ->
      raise ArgumentError, "unknown key #{inspect(key)} in #{context}"
  end

  defp build_events(%{"events" => [_ | _] = raw_events} = input) do
    halt? = Map.get(input, "expect_halt", false) == true

    # Error reasons are decoded to existing atoms only; the vehicle module
    # defines them, so it must be loaded before the first scenario decodes.
    Code.ensure_loaded!(Vehicle)

    events =
      Enum.map(raw_events, fn
        %{"between_polls" => between_polls} = event ->
          {:between_polls, between_polls!(between_polls, Map.delete(event, "between_polls"))}

        %{"snapshot" => true, "vehicle" => raw} ->
          {:snapshot, {:ok, TeslaApi.Vehicle.result(raw)}}

        %{"request" => request, "vehicle" => raw} ->
          {:requested_by, request!(request), {:ok, TeslaApi.Vehicle.result(raw)}}

        %{"vehicle" => raw} ->
          {:ok, TeslaApi.Vehicle.result(raw)}

        %{"error" => %{"too_many_request" => retry_after}}
        when is_integer(retry_after) and retry_after > 0 ->
          {:error, :too_many_request, retry_after}

        %{"error" => %{} = other} ->
          raise ArgumentError,
                ~s("error" takes a reason string or {"too_many_request": <seconds>}, ) <>
                  "got #{inspect(other)}"

        %{"error" => reason} when is_binary(reason) ->
          {:error, String.to_existing_atom(reason)}

        %{"stream" => value} when is_binary(value) ->
          stream_frame!(value)

        %{"stream" => other} ->
          raise ArgumentError,
                ~s("stream" takes the data:update wire CSV value string, got #{inspect(other)})

        %{"stream_control" => control} ->
          {:stream_delivery, stream_control!(control)}

        %{"call" => "suspend_logging", "running_poll" => %{"error" => reason}} ->
          {:call_delivery, {:suspend_logging, {:error, String.to_existing_atom(reason)}}}

        %{"running_poll" => running_poll} ->
          raise "a running_poll is an error next to a suspend_logging call, not " <>
                  inspect(running_poll)

        %{"call" => call} ->
          {:call_delivery, call_event!(call)}

        %{"clock" => ms} when is_integer(ms) ->
          {:clock_delivery, ms}

        %{"repair" => repair} ->
          {:repair_delivery, repair_event!(repair)}

        %{"clock" => other} ->
          raise ArgumentError, ~s("clock" takes an epoch in milliseconds, got #{inspect(other)})
      end)

    events = group_pauses(events)
    check_clock_monotonic!(events)
    check_between_polls!(events)

    case List.last(events) do
      {tag, _} when tag in @deliveries ->
        raise "a scenario cannot end in a stream, call, clock or repair event — the terminal " <>
                "must be an API event, because the causal barrier repeats it"

      {:error, _, _} ->
        raise "a scenario cannot end in a too_many_request event — its retry backoff " <>
                "keeps running under repeats, so it is never repeat-neutral and never a halt"

      {:error, _} when not halt? ->
        raise "a scenario cannot end in an error event — the unavailable counter keeps " <>
                "running under repeats, so an error terminal is never repeat-neutral " <>
                "(declare expect_halt if the vehicle is meant to stop polling)"

      {:error, _} ->
        events

      _ when halt? ->
        raise "expect_halt requires an error terminal — an API terminal repeats, " <>
                "so there is no halt to pin"

      _ ->
        events
    end
  end

  # A probe followed by a strict fetch is treated as one fetch cycle. In the
  # unreachable-assumption fetch it is one; in the reachable path the probe
  # can be the vehicle_unavailable fallback ending cycle N and the strict
  # fetch cycle N+1 — two fetches, but the fallback's result is discarded as
  # incomplete, so the terminal is equally unprocessed at capture and the
  # remedy is the same settling event. Every other pair spans two processed
  # cycles (a snapshot executes once per cycle, a strict fetch that got
  # asleep or offline is followed by the next cycle's probe, a call's strict
  # fetch by the next poll).
  @doc false
  def two_call_cycle?(:get_vehicle, :get_vehicle_with_state), do: true
  def two_call_cycle?(_first, _second), do: false

  # A clock event may not lie before any time the replay has already seen
  # in list order — payload times or earlier clock events. Checked here,
  # statically, because a raise inside the mock's serve would tear down the
  # vehicle's fetch task and surface as an opaque barrier timeout.
  defp check_clock_monotonic!(events) do
    events
    |> single_events()
    |> Enum.reduce(nil, fn
      {:clock_delivery, ms}, latest when is_integer(latest) and ms < latest ->
        raise "clock event #{ms} lies before the replay's time #{latest} at that point of " <>
                "the scenario — the clock only moves forward"

      {:clock_delivery, ms}, _latest ->
        ms

      {:stream_delivery, {:frame, _value, %DateTime{} = time}}, latest ->
        max_time(latest, DateTime.to_unix(time, :millisecond))

      {:ok, %TeslaApi.Vehicle{drive_state: %{timestamp: ts}}}, latest when is_integer(ts) ->
        max_time(latest, ts)

      {:snapshot, {:ok, %TeslaApi.Vehicle{drive_state: %{timestamp: ts}}}}, latest
      when is_integer(ts) ->
        max_time(latest, ts)

      _event, latest ->
        latest
    end)

    :ok
  end

  # Events between polls that follow each other arrive in the same pause.
  @doc false
  def group_pauses(events) do
    events
    |> Enum.chunk_by(&match?({:between_polls, _delivery}, &1))
    |> Enum.flat_map(fn
      [{:between_polls, _delivery} | _] = pause ->
        [{:between_polls, Enum.map(pause, fn {:between_polls, delivery} -> delivery end)}]

      events ->
        events
    end)
  end

  defp single_events(events) do
    Enum.flat_map(events, fn
      {:between_polls, deliveries} -> deliveries
      event -> [event]
    end)
  end

  # The poll before an event between polls is over with its answer. A delivery
  # in between belongs to the next poll, and after a too_many_request the vehicle
  # defers the poll the event leads to until the backoff is over. The answer to a
  # suspend_logging is the one to its strict fetch: the poll that runs meanwhile
  # is not over with it.
  @doc false
  def check_between_polls!(events) do
    for [before, answer, {:between_polls, _deliveries}] <-
          Enum.chunk_every([nil, nil | events], 3, 1, :discard) do
      if not ends_poll?(answer) do
        raise "an event between polls must follow the API event of the poll before it, " <>
                "which is no too_many_request"
      end

      if suspend_logging?(before) do
        raise "an event between polls must not follow the answer to a suspend_logging — a " <>
                "poll is still running, declare the answer to a further poll in between"
      end
    end

    :ok
  end

  defp suspend_logging?({:call_delivery, :suspend_logging}), do: true
  defp suspend_logging?({:call_delivery, {:suspend_logging, _running_poll}}), do: true
  defp suspend_logging?(_event), do: false

  defp ends_poll?(nil), do: false
  defp ends_poll?({:error, :too_many_request, _retry_after}), do: false

  defp ends_poll?({tag, _}) when tag in @deliveries, do: false

  defp ends_poll?(_api_event), do: true

  defp max_time(nil, ms), do: ms
  defp max_time(latest, ms), do: max(latest, ms)

  # User-action calls are staged like await facts: the whitelist grows with
  # the conversion PRs whose scenarios first need an action.
  defp call_event!("suspend_logging"), do: :suspend_logging
  defp call_event!("resume_logging"), do: :resume_logging
  defp call_event!("summary"), do: :summary

  defp call_event!(%{"update_car_settings" => attrs}),
    do: {:update_car_settings, settings_call!(attrs)}

  defp call_event!(%{"create_geofence" => attrs}),
    do: {:create_geofence, geofence_call!(attrs)}

  defp call_event!(other) do
    raise ArgumentError,
          ~s(unsupported call #{inspect(other)} — allowed: "suspend_logging", ) <>
            ~s("resume_logging", "summary", {"update_car_settings": {...}}, ) <>
            ~s({"create_geofence": {...}})
  end

  @geofence_fields ~w(name latitude longitude radius)

  defp geofence_call!(attrs) when attrs == %{} do
    raise ArgumentError, "create_geofence needs the geofence fields"
  end

  defp geofence_call!(attrs) when is_map(attrs) do
    Map.new(attrs, fn {key, value} ->
      if key in @geofence_fields do
        {String.to_existing_atom(key), value}
      else
        raise ArgumentError,
              "unknown geofence field #{inspect(key)} in create_geofence — " <>
                "allowed: #{inspect(@geofence_fields)}"
      end
    end)
  end

  defp geofence_call!(other) do
    raise ArgumentError, "create_geofence takes a map of geofence fields, got #{inspect(other)}"
  end

  # Only the six settings the vehicle applies in place: toggling `enabled`
  # restarts the vehicle supervisor (Settings.on_enabled_change/2 calls
  # Vehicles.restart/0), which is outside the replay.
  @settings_fields TeslaMate.Settings.CarSettings.__schema__(:fields) -- [:id, :enabled]

  defp settings_call!(attrs) when attrs == %{} do
    raise ArgumentError, "update_car_settings needs at least one settings field"
  end

  defp settings_call!(attrs) when is_map(attrs) do
    Map.new(attrs, fn {key, value} ->
      cond do
        key == "enabled" ->
          raise ArgumentError,
                "update_car_settings refuses \"enabled\": toggling it restarts the " <>
                  "vehicle supervisor (Vehicles.restart/0), which is outside the replay"

        String.to_atom(key) in @settings_fields ->
          {String.to_atom(key), value}

        true ->
          raise ArgumentError,
                "unknown settings field #{inspect(key)} in update_car_settings — " <>
                  "allowed: #{inspect(@settings_fields)}"
      end
    end)
  end

  defp settings_call!(other) do
    raise ArgumentError,
          "update_car_settings takes a map of settings fields, got #{inspect(other)}"
  end

  # The repairs that run outside the vehicle: production's own, on its
  # schedule, and the documented manual fixes.
  defp repair_event!("elevation"), do: :elevation
  defp repair_event!("close_drive"), do: :close_drive

  defp repair_event!(other) do
    raise ArgumentError,
          ~s(unsupported repair #{inspect(other)} — allowed: "elevation", "close_drive")
  end

  # The documented manual fix for a drive that was never closed
  # (website/docs/maintenance/manually_fixing_data.mdx): the rpc line hands
  # the drive by its id to the production Log.close_drive/1. A replay has
  # one car, so the drive is the one open drive there is.
  @doc false
  def close_open_drive do
    open = Repo.all(Ecto.Query.from(drive in Log.Drive, where: is_nil(drive.end_date)))

    case open do
      [drive] ->
        {:ok, %Log.Drive{}} = Log.close_drive(drive)
        :ok

      drives ->
        raise "a close_drive repair needs exactly one open drive, found #{length(drives)}"
    end
  end

  # The reconnecting controls (too_many_disconnects, tokens_expired) call
  # back into the API synchronously; the stream seam answers that.
  # A poll asks for the vehicle's state alone or for all of its data.
  defp request!("state"), do: :get_vehicle
  defp request!("vehicle_data"), do: :get_vehicle_with_state

  defp request!(other) do
    raise ArgumentError, ~s("request" takes "state" or "vehicle_data", got #{inspect(other)})
  end

  @stream_controls ~w(inactive vehicle_offline too_many_disconnects tokens_expired connected
                      garbled connection_failed)

  defp stream_control!("garbled"), do: {:blind, :garbled}
  defp stream_control!("connection_failed"), do: {:blind, :connection}
  defp stream_control!(%{"close_frame" => nil}), do: {:disconnected, {:remote, :normal}}
  defp stream_control!(%{"close_frame" => code}), do: {:disconnected, {:remote, code, ""}}

  defp stream_control!(control) when control in @stream_controls,
    do: String.to_existing_atom(control)

  defp stream_control!(other) do
    raise ArgumentError,
          "unsupported stream_control #{inspect(other)} — allowed: " <>
            ~s(#{inspect(@stream_controls)} and {"close_frame": <code or null>})
  end

  defp stream_frame!(value) do
    %TeslaApi.Stream.Data{time: %DateTime{} = time} = TeslaApi.Stream.decode_frame!(value)
    {:stream_delivery, {:frame, value, time}}
  end

  # The whitelist grows with the scenarios that first need an event.
  defp between_polls!(true, %{"call" => call} = event)
       when call in ["resume_logging", "summary"] and map_size(event) == 1,
       do: {:call_delivery, call_event!(call)}

  defp between_polls!(true, %{"stream" => value} = event)
       when is_binary(value) and map_size(event) == 1,
       do: stream_frame!(value)

  defp between_polls!(true, %{"stream_control" => control} = event) when map_size(event) == 1,
    do: {:stream_delivery, stream_control!(control)}

  defp between_polls!(between_polls, event) do
    raise ArgumentError,
          ~s("between_polls" is true next to a stream event, a resume_logging or a summary ) <>
            "call and nothing else, got #{inspect(between_polls)} next to #{inspect(event)}"
  end

  # What ApiMock executes for a delivery.
  defp wrap_delivery({:clock_delivery, ms}), do: [{:clock_delivery, fn -> Clock.set!(ms) end}]

  defp wrap_delivery({:stream_delivery, {:frame, _value, %DateTime{} = time}} = frame) do
    ms = DateTime.to_unix(time, :millisecond)
    [{:clock_delivery, fn -> Clock.advance(ms) end}, frame]
  end

  defp wrap_delivery({tag, _} = delivery) when tag in [:stream_delivery, :call_delivery],
    do: [delivery]

  defp wrap_delivery({:repair_delivery, :elevation}),
    do: [{:repair_delivery, &__MODULE__.Terrain.repair_elevation/0}]

  defp wrap_delivery({:repair_delivery, :close_drive}),
    do: [{:repair_delivery, &__MODULE__.close_open_drive/0}]

  # Serve indices are assigned to API events only: deliveries never
  # execute a serve closure, so they cannot touch the terminal execution
  # counter that anchors the causal barrier and the vacuity probe.
  @doc false
  def index_events(events) do
    Enum.map_reduce(events, 0, fn
      {tag, _} = delivery, count when tag in @deliveries ->
        {delivery, count}

      result, count ->
        {{:api, count + 1, result}, count + 1}
    end)
  end

  # A scenario that pins a crash-and-restart declares it; the declaration
  # inverts the crash contract and must name its convergence point.
  @doc false
  def expect_restart?(input) do
    case Map.get(input, "expect_restart", false) do
      false ->
        false

      true ->
        if Map.get(input, "await", %{}) == %{} do
          raise "expect_restart requires a declared convergence outcome in await " <>
                  "(#{input["description"]})"
        end

        true

      other ->
        raise ArgumentError,
              "expect_restart must be true or absent, got #{inspect(other)} " <>
                "(#{input["description"]})"
    end
  end

  # A scenario that pins the vehicle stopping to poll declares it; the
  # declaration replaces the causal barrier with the timeout read and
  # therefore excludes the barrier-based facts.
  @doc false
  def expect_halt?(input) do
    case Map.get(input, "expect_halt", false) do
      false ->
        false

      true ->
        if Map.get(input, "expect_restart", false) == true do
          raise "expect_halt and expect_restart exclude each other " <>
                  "(#{input["description"]})"
        end

        if Map.get(input, "await", %{}) != %{} do
          raise "expect_halt takes no await — nothing repeats after the halt, so the " <>
                  "facts have no convergence point (#{input["description"]})"
        end

        true

      other ->
        raise ArgumentError,
              "expect_halt must be true or absent, got #{inspect(other)} " <>
                "(#{input["description"]})"
    end
  end

  defp import?(input) do
    case Map.get(input, "import", false) do
      value when is_boolean(value) -> value
      other -> raise ArgumentError, "import must be true or absent, got #{inspect(other)}"
    end
  end

  # The halt is read, not waited for: once the fetch task that received the
  # terminal has cleared, the state machine either holds a scheduled fetch
  # (a state_timeout) or nothing — gen_statem exposes its pending timeouts
  # through :sys.get_status/1.
  defp assert_halt!(vehicle, total, description) do
    # One snapshot answers both questions: the "State" entry carries the
    # vehicle data (its fetch task), the "Time-outs" entry the pending
    # timers — read together, so the timers belong to the state in which
    # the task had cleared.
    {_state, timeouts} = await_halt_snapshot(vehicle, 200, description)

    receive do
      {:api_event_served, ^total, _action} ->
        flunk(
          "expect_halt is declared but the vehicle served the terminal again — #{description}"
        )
    after
      0 -> :ok
    end

    # The halt is the absence of a fetch timer — schedule_fetch/3 only ever
    # sets {:state_timeout, :fetch}; other timers (the position-storing
    # timeout of an online phase) are not polls and may remain.
    if Enum.any?(timeouts, &match?({:state_timeout, :fetch}, &1)) do
      flunk(
        "expect_halt is declared but the vehicle kept polling: pending timeouts " <>
          "#{inspect(timeouts)} — #{description}"
      )
    end
  end

  defp await_halt_snapshot(_vehicle, 0, description),
    do: flunk("the vehicle's fetch task never cleared after the halt terminal — #{description}")

  defp await_halt_snapshot(vehicle, attempts, description) do
    case status_snapshot(vehicle) do
      {{_state, %{task: nil}}, {_count, timeouts}} = snapshot ->
        {elem(snapshot, 0), timeouts}

      _ ->
        Process.sleep(5)
        await_halt_snapshot(vehicle, attempts - 1, description)
    end
  end

  # gen_statem's sys status: the "State" entry holds {state, data}, the
  # "Time-outs" entry {count, [{type, message}]}.
  defp status_snapshot(vehicle) do
    {:status, _pid, _module, [_pdict, _sys, _parent, _dbg, misc]} = :sys.get_status(vehicle)

    entries = misc |> Keyword.get_values(:data) |> List.flatten()

    state =
      Enum.find_value(entries, fn
        {~c"State", state} -> state
        _ -> nil
      end) || raise "sys.get_status did not report the state machine's state"

    timeouts =
      Enum.find_value(entries, fn
        {~c"Time-outs", timeouts} -> timeouts
        _ -> nil
      end) || raise "sys.get_status did not report the state machine's timeouts"

    {state, timeouts}
  end

  @position_fields TeslaMate.Log.Position.__schema__(:fields) --
                     [:id, :car_id, :drive_id, :inserted_at, :updated_at]

  @update_fields TeslaMate.Log.Update.__schema__(:fields) -- [:id, :car_id]

  defp create_seed(input, car) do
    case Map.get(input, "seed") do
      nil ->
        :ok

      %{} = seed when map_size(seed) > 0 ->
        unknown = Map.keys(seed) -- ["positions", "updates"]

        if unknown != [] do
          raise ArgumentError,
                ~s(seed takes {"positions": [...]} and/or {"updates": [...]}, ) <>
                  "got keys #{inspect(unknown)}"
        end

        for attrs <- seed_positions!(Map.get(seed, "positions")) do
          case Log.insert_position(car, attrs) do
            {:ok, _} -> :ok
            {:error, changeset} -> raise "seed position rejected: #{inspect(changeset.errors)}"
          end
        end

        # Log has no whole-row insert for updates (start_update/2 and
        # insert_missed_update/3 date the row themselves), so the seed goes
        # through the production changeset directly.
        for attrs <- seed_updates!(Map.get(seed, "updates")) do
          case %Log.Update{car_id: car.id} |> Log.Update.changeset(attrs) |> Repo.insert() do
            {:ok, _} -> :ok
            {:error, changeset} -> raise "seed update rejected: #{inspect(changeset.errors)}"
          end
        end

        :ok

      other ->
        raise ArgumentError,
              ~s(seed takes {"positions": [...]} and/or {"updates": [...]}, got #{inspect(other)})
    end
  end

  defp seed_updates!(nil), do: []
  defp seed_updates!([]), do: raise(ArgumentError, "seed.updates must not be empty")

  defp seed_updates!(updates) when is_list(updates),
    do: Enum.map(updates, &seed_row!(&1, @update_fields, "seed.updates", "update"))

  defp seed_updates!(other),
    do: raise(ArgumentError, "seed.updates takes a list of rows, got #{inspect(other)}")

  defp seed_row!(attrs, fields, section, kind) do
    Map.new(attrs, fn {key, value} ->
      atom = String.to_atom(key)

      if atom in fields do
        {atom, value}
      else
        raise ArgumentError,
              "unknown #{kind} field #{inspect(key)} in #{section} — allowed: #{inspect(fields)}"
      end
    end)
  end

  defp seed_positions!(nil), do: []
  defp seed_positions!([]), do: raise(ArgumentError, "seed.positions must not be empty")

  defp seed_positions!(positions) when is_list(positions),
    do: Enum.map(positions, &seed_row!(&1, @position_fields, "seed.positions", "position"))

  defp seed_positions!(other),
    do: raise(ArgumentError, "seed.positions takes a list of rows, got #{inspect(other)}")

  # The test terrain answers the declared rows for this replay only.
  defp declare_terrain(input) do
    TerrainMock.declare(terrain!(Map.get(input, "terrain", [])))
    ExUnit.Callbacks.on_exit(TerrainMock, fn -> TerrainMock.declare([]) end)
  end

  defp terrain!(rows) when is_list(rows) do
    Enum.map(rows, fn
      %{"latitude" => lat, "longitude" => lng, "elevation" => elevation} = row
      when map_size(row) == 3 and is_number(lat) and is_number(lng) and is_number(elevation) ->
        {{lat, lng}, {:ok, elevation}}

      %{
        "latitude" => lat,
        "longitude" => lng,
        "elevation" => elevation,
        "unavailable_lookups" => n
      } = row
      when map_size(row) == 4 and is_number(lat) and is_number(lng) and is_number(elevation) and
             is_integer(n) and n > 0 ->
        {{lat, lng}, {:after_unavailable, n, {:ok, elevation}}}

      row ->
        raise ArgumentError,
              "terrain rows take the numbers latitude, longitude and elevation, optionally " <>
                "with a positive integer of unavailable_lookups, got #{inspect(row)}"
    end)
  end

  defp terrain!(other),
    do: raise(ArgumentError, "terrain takes a list of rows, got #{inspect(other)}")

  defp create_geofences(input) do
    for geofence <- Map.get(input, "geofences", []) do
      attrs = atomize_keys!(geofence, ~s(geofence #{inspect(geofence["name"])}))

      case Locations.create_geofence(attrs) do
        {:ok, _} ->
          :ok

        {:error, changeset} ->
          raise "fixture geofence #{inspect(geofence["name"])} rejected: #{inspect(changeset.errors)}"
      end
    end
  end

  # The replay starts at the scenario's smallest payload time, and an interval
  # earlier if an answer without a time comes first; otherwise the data would lie
  # before the state that it ends. A scenario without any payload timestamp
  # (asleep/offline only) starts at the epoch.
  @before_first_payload_ms 30_000

  defp initial_clock(%{"events" => events}) do
    first_answer = Enum.find(events, &(is_map_key(&1, "vehicle") or is_map_key(&1, "error")))

    case {collect_timestamps(events), collect_timestamps(first_answer)} do
      {[], _none} -> Clock.epoch()
      {timestamps, []} -> Enum.min(timestamps) - @before_first_payload_ms
      {timestamps, _first} -> Enum.min(timestamps)
    end
  end

  # The field the vehicle dates rows with; nil for payloads without one.
  defp payload_time({:ok, %TeslaApi.Vehicle{drive_state: %{timestamp: ts}}}) when is_integer(ts),
    do: ts

  defp payload_time(_result), do: nil

  defp collect_timestamps(%{} = map) do
    Enum.flat_map(map, fn
      {"timestamp", ts} when is_integer(ts) -> [ts]
      {_key, value} -> collect_timestamps(value)
    end)
  end

  defp collect_timestamps(list) when is_list(list),
    do: Enum.flat_map(list, &collect_timestamps/1)

  defp collect_timestamps(_value), do: []

  ## Awaited outcomes

  @await_deadline_ms 10_000

  defp await_serve(total, vehicle, phase, description) do
    receive do
      {:api_event_served, ^total, action} -> action
    after
      5_000 ->
        case vehicle_state(vehicle) do
          {:suspended, _} ->
            raise "the replay is stuck in :suspended (#{phase}) — the suspend poll " <>
                    "interval starves the terminal; resume or sleep the scenario " <>
                    "(#{description})"

          other ->
            flunk(
              "the terminal event was not served (#{phase}; vehicle state: " <>
                "#{inspect(other)}) — #{description}"
            )
        end
    end
  end

  defp vehicle_state(vehicle) do
    {state, _data} = :sys.get_state(vehicle)
    state
  catch
    :exit, _ -> :no_longer_running
  end

  defp await_outcomes(await, _car, _name) when await == %{}, do: :ok

  defp await_outcomes(await, car, name) do
    deadline = System.monotonic_time(:millisecond) + @await_deadline_ms
    wait_outcomes(await, car, name, deadline)
  end

  defp wait_outcomes(await, car, name, deadline) do
    cond do
      outcomes_met?(await, car) ->
        # Termination barrier: the outcome cycle's own effects (its commit
        # precedes its broadcast) are proven complete by one further serve.
        assert_receive {:api_event_served, _, _}, 5_000
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("""
        awaited outcome never happened — #{name}
        #{actuals_report(await, car)}
        """)

      true ->
        receive do
          {:api_event_served, _, _} -> wait_outcomes(await, car, name, deadline)
        after
          1_000 -> wait_outcomes(await, car, name, deadline)
        end
    end
  end

  defp outcomes_met?(await, car), do: Enum.all?(await, &outcome_met?(&1, car))

  defp outcome_met?({"state", state}, car),
    do: count_rows("states", "end_date IS NULL AND state::text = $2", [car.id, state]) > 0

  defp outcome_met?({"drives_closed", n}, car),
    do: count_rows("drives", "end_date IS NOT NULL", [car.id]) == n

  defp outcome_met?({"positions", n}, car),
    do: count_rows("positions", "TRUE", [car.id]) == n

  defp count_rows(table, condition, params) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM #{table} WHERE car_id = $1 AND #{condition}", params)

    count
  end

  defp actuals_report(await, car) do
    Enum.map_join(await, "\n", fn {fact, expected} ->
      "  #{fact}: expected #{inspect(expected)}, actual #{inspect(actual_value(fact, car))}"
    end)
  end

  defp actual_value("state", car) do
    %{rows: rows} =
      Repo.query!(
        "SELECT state::text FROM states WHERE car_id = $1 AND end_date IS NULL",
        [car.id]
      )

    case rows do
      [[state]] -> state
      [] -> nil
    end
  end

  defp actual_value("drives_closed", car) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM drives WHERE car_id = $1 AND end_date IS NOT NULL", [
        car.id
      ])

    count
  end

  defp actual_value("positions", car), do: count_rows("positions", "TRUE", [car.id])

  ## Capture

  defp drain_mqtt(acc, car) do
    receive do
      {MqttPublisherMock, {:publish, topic, payload, _opts}} ->
        # The car id is masked in the topic and in the payload alike: a
        # discovery payload names state topics, unique ids, the device
        # identifier and the fallback device name by the id.
        topic = mask_car_id(topic, car)

        payload =
          payload |> to_string() |> mask_car_id(car) |> canonical_payload() |> mask_version()

        acc = Map.update(acc, topic, [payload], &[payload | &1])
        drain_mqtt(acc, car)
    after
      0 ->
        Map.new(acc, fn {topic, values} -> {topic, values |> Enum.reverse() |> Enum.dedup()} end)
    end
  end

  defp mask_car_id(string, car) do
    id = Integer.to_string(car.id)

    string
    |> String.replace(~r"/cars/#{id}(?!\d)", "/cars/$car")
    # With a namespace and "car" in between, in the ids of a device
    |> String.replace(~r"(teslamate(?:_[a-z]+)*_)#{id}(?!\d)", "\\1$car")
    |> String.replace(~r"Tesla ##{id}(?!\d)", "Tesla #$car")
  end

  # The discovery origin carries TeslaMate's own version, which every release
  # changes. Only the version this build was compiled with is masked, so a
  # different one still diverges. Read it at replay time: a copy compiled into
  # this module goes stale when VERSION changes and this file does not.
  defp mask_version(%{"origin" => %{"sw_version" => version} = origin} = payload) do
    if version == TeslaMate.Version.version() do
      %{payload | "origin" => %{origin | "sw_version" => "$teslamate_version"}}
    else
      payload
    end
  end

  defp mask_version(payload), do: payload

  @mqtt_texts %{
    "namespace" => :namespace,
    "discovery_prefix" => :discovery_prefix,
    "discovery_base_url" => :discovery_base_url
  }

  # `mqtt.discovery` switches Home Assistant discovery on for the replay.
  defp discovery?(input) do
    case input |> mqtt!() |> Map.get("discovery", false) do
      flag when is_boolean(flag) -> flag
      other -> raise ArgumentError, "mqtt.discovery must be a boolean, got #{inspect(other)}"
    end
  end

  # Absent instead of nil when not declared, as Mqtt passes them on.
  defp mqtt_texts(input) do
    for {key, value} <- mqtt!(input), is_map_key(@mqtt_texts, key) do
      unless is_binary(value) and value != "" do
        raise ArgumentError, "mqtt.#{key} must be a text, got #{inspect(value)}"
      end

      {@mqtt_texts[key], value}
    end
  end

  defp mqtt!(input) do
    known = ["discovery" | Map.keys(@mqtt_texts)]

    case Map.get(input, "mqtt", %{}) do
      %{} = mqtt ->
        case Map.keys(mqtt) -- known do
          [] ->
            mqtt

          unknown ->
            raise ArgumentError,
                  "mqtt takes #{Enum.join(known, ", ")}, got keys #{inspect(unknown)}"
        end

      other ->
        raise ArgumentError, "mqtt takes a map, got #{inspect(other)}"
    end
  end

  # A payload that is a JSON object or array is stored decoded: the key order
  # of an encoded map is not a portable representation (it differs between
  # runtimes), so goldens hold the structure, never the byte sequence. Its
  # numbers stay tokens, since their notation is what a consumer reads.
  # Scalar payloads ("80", "true", plain strings) stay untouched.
  def canonical_payload("{" <> _ = payload), do: decode_or_keep(payload)
  def canonical_payload("[" <> _ = payload), do: decode_or_keep(payload)
  def canonical_payload(payload), do: payload

  defp decode_or_keep(payload) do
    case JsonNumber.decode(payload) do
      {:ok, decoded} -> decoded
      {:error, _} -> payload
    end
  end

  defp flush_notifications do
    receive do
      {mock, _} when mock in [ApiMock, SettingsMock, VehiclesMock, __MODULE__.Vehicles] ->
        flush_notifications()

      {:api_event_served, _, _} ->
        flush_notifications()

      {:awaits_vacuous?, _} ->
        flush_notifications()

      {:"$websockex_cast", _} ->
        flush_notifications()
    after
      0 -> :ok
    end
  end

  # car_id is the replay's car, pinned as "$car"; nil when the replay has
  # none (an import that never got to create its car).
  defp dump_db(car_id, tables) do
    raw =
      Map.new(tables, fn table ->
        %{columns: columns, rows: rows} = Repo.query!("SELECT * FROM #{table} ORDER BY id")
        {table, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}
      end)

    id_map = build_id_map(raw)

    Map.new(raw, fn {table, rows} ->
      {table, Enum.map(rows, &canonicalize_row(&1, table, id_map, car_id))}
    end)
  end

  # LineParser replaces the CSV id with a random number, which becomes the
  # car's eid: two record runs may draw the same one, so the double-run diff
  # cannot be relied on to mask it. The source key is a hash of the absolute
  # directory path, which differs between checkouts; only the key of the
  # scenario's own directory is masked, so a different one still diverges.
  defp mask_import_values(database, source_key) do
    database
    |> Map.update!("cars", fn cars -> Enum.map(cars, &Map.put(&1, "eid", @volatile)) end)
    |> Map.update!("import_runs", fn runs ->
      Enum.map(runs, fn
        %{"source_key" => ^source_key} = run -> %{run | "source_key" => "$source_key"}
        run -> run
      end)
    end)
  end

  defp build_id_map(raw) do
    for {table, rows} <- raw, {row, index} <- Enum.with_index(rows, 1), into: %{} do
      {{table, row["id"]}, "#{Map.fetch!(@singular, table)}_#{index}"}
    end
  end

  @fk_tables %{
    "settings_id" => "car_settings",
    "drive_id" => "drives",
    "charging_process_id" => "charging_processes",
    "position_id" => "positions",
    "start_position_id" => "positions",
    "end_position_id" => "positions",
    "start_address_id" => "addresses",
    "end_address_id" => "addresses",
    "address_id" => "addresses",
    "start_geofence_id" => "geofences",
    "end_geofence_id" => "geofences",
    "geofence_id" => "geofences",
    "run_id" => "import_runs"
  }

  defp canonicalize_row(row, table, id_map, car_id) do
    Map.new(row, fn
      {"id", id} when table == "cars" ->
        {"id", if(id == car_id, do: "$car", else: Map.fetch!(id_map, {table, id}))}

      {"id", id} ->
        {"id", Map.fetch!(id_map, {table, id})}

      {"car_id", nil} ->
        {"car_id", nil}

      # Another car's id gets its row label: a raw id comes from a sequence
      # the sandbox does not roll back.
      {"car_id", id} ->
        {"car_id", if(id == car_id, do: "$car", else: Map.get(id_map, {"cars", id}, id))}

      {column, _value} when column in @always_volatile_columns ->
        {column, @volatile}

      {column, value} when is_map_key(@fk_tables, column) ->
        case value do
          nil -> {column, nil}
          id -> {column, Map.fetch!(id_map, {Map.fetch!(@fk_tables, column), id})}
        end

      {column, value} ->
        {column, to_jsonable(value)}
    end)
  end

  defp to_jsonable(%Decimal{} = d), do: Decimal.to_string(d)
  defp to_jsonable(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_jsonable(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt)
  defp to_jsonable(value), do: value

  defp reset_db do
    Repo.query!("TRUNCATE cars, car_settings, addresses, geofences, import_runs CASCADE")
  end

  # Golden files are written with sorted keys throughout, so a recorded file
  # is byte-identical regardless of the machine that recorded it.
  def canonical_order(%JsonNumber{} = number), do: number

  def canonical_order(%{} = map) do
    map
    |> Enum.map(fn {key, value} -> {key, canonical_order(value)} end)
    |> Enum.sort_by(fn {key, _} -> key end)
    |> Jason.OrderedObject.new()
  end

  def canonical_order(list) when is_list(list), do: Enum.map(list, &canonical_order/1)
  def canonical_order(value), do: value

  ## Golden: masking & comparison

  def mask_volatile(%JsonNumber{} = number, number), do: number
  def mask_volatile(%JsonNumber{}, _second), do: @volatile
  def mask_volatile(_first, %JsonNumber{}), do: @volatile

  def mask_volatile(first, second) when is_map(first) and is_map(second) do
    keys = Enum.uniq(Map.keys(first) ++ Map.keys(second))

    Map.new(keys, fn key ->
      {key, mask_volatile(Map.get(first, key, :__missing__), Map.get(second, key, :__missing__))}
    end)
  end

  def mask_volatile(first, second) when is_list(first) and is_list(second) do
    if length(first) == length(second) do
      Enum.zip_with(first, second, &mask_volatile/2)
    else
      @volatile
    end
  end

  def mask_volatile(value, value), do: value
  def mask_volatile(_first, _second), do: @volatile

  defp assert_equivalent(expected, actual, name, input) do
    case mismatch_message(name, expected, actual, input) do
      nil -> :ok
      message -> flunk(message)
    end
  end

  # The comparison message: the first divergence, and — when it lies in a
  # dated row — the scenario event whose cycle created that row, so the
  # reader lands on the event instead of hunting the row's date.
  @doc false
  def mismatch_message(name, expected, actual, input) do
    case diff(expected, actual) do
      nil ->
        nil

      {path, exp, act} ->
        """
        characterization mismatch in #{name}
        first divergence at #{Enum.join(path, ".")}
        expected: #{inspect(exp)}
        actual:   #{inspect(act)}
        """ <> attribution_lines(path, expected, actual, input)
    end
  end

  # An import scenario has no event list to attribute a row to.
  defp attribution_lines(_path, _expected, _actual, %{"csv_import" => _}), do: ""

  defp attribution_lines(
         ["database", table, "[" <> _ = position, column],
         expected,
         actual,
         input
       ) do
    index =
      position |> String.trim_leading("[") |> String.trim_trailing("]") |> String.to_integer()

    expected_row = row_at(expected, table, index)
    actual_row = row_at(actual, table, index)

    created =
      case row_date(expected_row, actual_row, ["date", "start_date"]) do
        nil -> ""
        date -> "row dated #{date} — created #{attribute_date(date, input)}\n"
      end

    closed =
      case column == "end_date" && row_date(expected_row, actual_row, ["end_date"]) do
        date when is_binary(date) ->
          "row closed #{date} — closed #{attribute_date(date, input)}\n"

        _ ->
          ""
      end

    created <> closed
  end

  defp attribution_lines(_path, _expected, _actual, _input), do: ""

  defp row_at(capture, table, index) do
    case get_in(capture, ["database", table]) do
      rows when is_list(rows) -> Enum.at(rows, index, :__missing__)
      _ -> :__missing__
    end
  end

  # The row's date: from the golden, from the capture when the golden's is
  # masked or the row exists only there.
  defp row_date(expected_row, actual_row, columns) do
    Enum.find_value(columns, fn column ->
      Enum.find_value([expected_row, actual_row], fn
        %{} = row ->
          case Map.get(row, column) do
            value when is_binary(value) and value != @volatile -> value
            _ -> nil
          end

        _ ->
          nil
      end)
    end)
  end

  # Attribution rule, derived from the replay clock: every serve raises the
  # clock to at least its payload time and clock events set it explicitly,
  # so a row dated d was created in the cycle of the last event whose time
  # is <= d. Ticks between timed events do not identify an event
  # (Clock.serve/1 runs per closure execution — snapshot twice, terminal
  # repeats, error fallback), so the distance is reported instead.
  @doc false
  def attribute_date(date, input) do
    with {:ok, naive} <- NaiveDateTime.from_iso8601(date),
         ms = naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond),
         {position, kind, time, serve} <- last_event_at_or_before(timeline(input), ms) do
      label =
        "event #{position} (#{kind}#{if serve, do: ", serve #{serve}", else: ""}, #{time_label(kind)} #{time})"

      case ms - time do
        0 -> "in the cycle of #{label}"
        gap -> "#{gap} ms after #{label}"
      end
    else
      :before_first_event -> "before the first event (seed or clock-dated)"
      _ -> "at a date that is not attributable"
    end
  end

  defp time_label("clock"), do: "value"
  defp time_label("stream"), do: "time"
  defp time_label(_kind), do: "timestamp"

  defp last_event_at_or_before(timeline, ms) do
    timeline
    |> Enum.filter(fn {_position, _kind, time, _serve} -> time <= ms end)
    |> List.last() || :before_first_event
  end

  # Timed events of the scenario in list order: {position, kind, time,
  # serve index}. API events carry their index from index_events/1;
  # asleep, offline, error, call and control events have no time.
  defp timeline(%{"events" => raw_events}) do
    {_serve, entries} =
      raw_events
      |> Enum.with_index(1)
      |> Enum.reduce({0, []}, fn {event, position}, {serve, acc} ->
        case event do
          %{"vehicle" => raw} ->
            serve = serve + 1

            case get_in(raw, ["drive_state", "timestamp"]) do
              ts when is_integer(ts) -> {serve, [{position, "vehicle", ts, serve} | acc]}
              _ -> {serve, acc}
            end

          %{"error" => _} ->
            {serve + 1, acc}

          %{"clock" => ms} when is_integer(ms) ->
            {serve, [{position, "clock", ms, nil} | acc]}

          %{"stream" => value} when is_binary(value) ->
            %TeslaApi.Stream.Data{time: %DateTime{} = time} = TeslaApi.Stream.decode_frame!(value)
            {serve, [{position, "stream", DateTime.to_unix(time, :millisecond), nil} | acc]}

          _ ->
            {serve, acc}
        end
      end)

    Enum.reverse(entries)
  end

  def diff(expected, actual) do
    case diff(expected, actual, []) do
      nil -> nil
      {path, exp, act} -> {Enum.reverse(path), exp, act}
    end
  end

  defp diff(@volatile, _actual, _path), do: nil
  defp diff(%JsonNumber{} = number, number, _path), do: nil
  defp diff(%JsonNumber{} = expected, actual, path), do: {path, expected, actual}
  defp diff(expected, %JsonNumber{} = actual, path), do: {path, expected, actual}

  defp diff(expected, actual, path) when is_map(expected) and is_map(actual) do
    keys = Enum.uniq(Map.keys(expected) ++ Map.keys(actual))

    Enum.find_value(keys, fn key ->
      diff(Map.get(expected, key, :__missing__), Map.get(actual, key, :__missing__), [key | path])
    end)
  end

  defp diff(expected, actual, path) when is_list(expected) and is_list(actual) do
    expected
    |> pad_zip(actual)
    |> Enum.with_index()
    |> Enum.find_value(fn {{exp, act}, index} -> diff(exp, act, ["[#{index}]" | path]) end)
  end

  defp diff(value, value, _path), do: nil
  defp diff(expected, actual, path), do: {path, expected, actual}

  defp pad_zip(left, right) do
    count = max(length(left), length(right))
    pad = fn list -> list ++ List.duplicate(:__missing__, count - length(list)) end
    Enum.zip(pad.(left), pad.(right))
  end
end
