defmodule TeslaMate.CharacterizationHarnessTest do
  use ExUnit.Case, async: true

  alias TeslaMate.Characterization
  alias TeslaMate.Characterization.{Import, JsonNumber}
  alias TeslaMate.Import.Status

  describe "record_mode/1" do
    test "absent, empty, 0 and false mean off" do
      for value <- [nil, "", "0", "false"] do
        assert Characterization.record_mode(value) == :off
      end
    end

    test "1 and true record missing goldens" do
      assert Characterization.record_mode("1") == :missing
      assert Characterization.record_mode("true") == :missing
    end

    test "all re-records everything" do
      assert Characterization.record_mode("all") == :all
    end

    test "only:<name> targets one golden, tree-scoped — identifiers cannot collide with modes" do
      assert Characterization.record_mode("only:drive") == {:only, {:content, "drive"}}
      assert Characterization.record_mode("only:all") == {:only, {:content, "all"}}

      assert Characterization.record_mode("only:selftest/pipeline") ==
               {:only, {:selftest, "pipeline"}}
    end

    test "unknown values raise instead of silently selecting a mode" do
      assert_raise ArgumentError, fn -> Characterization.record_mode("yes") end
      assert_raise ArgumentError, fn -> Characterization.record_mode("only:") end
      assert_raise ArgumentError, fn -> Characterization.record_mode("only:selftest/") end
    end
  end

  describe "index_events/1" do
    test "serve indices go to API events only — deliveries stay uncounted" do
      events = [
        {:ok, :a},
        {:stream_delivery, :frame1},
        {:call_delivery, :suspend_logging},
        {:clock_delivery, 1_704_067_500_000},
        {:repair_delivery, :elevation},
        {:between_polls, [{:call_delivery, :resume_logging}]},
        {:snapshot, {:ok, :b}},
        {:ok, :c}
      ]

      assert {indexed, 3} = Characterization.index_events(events)

      assert indexed == [
               {:api, 1, {:ok, :a}},
               {:stream_delivery, :frame1},
               {:call_delivery, :suspend_logging},
               {:clock_delivery, 1_704_067_500_000},
               {:repair_delivery, :elevation},
               {:between_polls, [{:call_delivery, :resume_logging}]},
               {:api, 2, {:snapshot, {:ok, :b}}},
               {:api, 3, {:ok, :c}}
             ]
    end
  end

  test "group_pauses/1 puts events between polls that follow each other into one pause" do
    assert Characterization.group_pauses([
             {:ok, :a},
             {:between_polls, :frame1},
             {:between_polls, :frame2},
             {:ok, :b},
             {:stream_delivery, :frame3},
             {:between_polls, :call},
             {:ok, :c}
           ]) == [
             {:ok, :a},
             {:between_polls, [:frame1, :frame2]},
             {:ok, :b},
             {:stream_delivery, :frame3},
             {:between_polls, [:call]},
             {:ok, :c}
           ]
  end

  describe "check_between_polls!/1" do
    @between_polls {:between_polls, [{:call_delivery, :resume_logging}]}

    test "an event between polls follows the answer that ends a poll" do
      for answer <- [{:ok, :a}, {:snapshot, {:ok, :a}}, {:error, :timeout}] do
        assert Characterization.check_between_polls!([answer, @between_polls, {:ok, :b}]) == :ok
      end
    end

    test "it does not start a scenario, nor follow a delivery or a too_many_request" do
      for before <- [
            [],
            [{:ok, :a}, {:clock_delivery, 1_704_067_500_000}],
            [{:ok, :a}, {:call_delivery, :suspend_logging}],
            [{:error, :too_many_request, 900}]
          ] do
        assert_raise RuntimeError, ~r/must follow the API event of the poll before it/, fn ->
          Characterization.check_between_polls!(before ++ [@between_polls, {:ok, :b}])
        end
      end
    end

    test "it follows a suspend_logging only after a further poll" do
      for call <- [:suspend_logging, {:suspend_logging, {:error, :timeout}}] do
        suspended = [{:ok, :a}, {:call_delivery, call}, {:ok, :b}]

        assert_raise RuntimeError, ~r/must not follow the answer to a suspend_logging/, fn ->
          Characterization.check_between_polls!(suspended ++ [@between_polls, {:ok, :c}])
        end

        assert Characterization.check_between_polls!(
                 suspended ++ [{:ok, :c}, @between_polls, {:ok, :d}]
               ) == :ok
      end
    end
  end

  describe "two_call_cycle?/2" do
    test "only probe followed by strict fetch is one cycle" do
      assert Characterization.two_call_cycle?(:get_vehicle, :get_vehicle_with_state)
      refute Characterization.two_call_cycle?(:get_vehicle_with_state, :get_vehicle)
      refute Characterization.two_call_cycle?(:get_vehicle_with_state, :get_vehicle_with_state)
      refute Characterization.two_call_cycle?(:get_vehicle, :get_vehicle)
    end
  end

  describe "expect_restart?/1" do
    test "true declares it, absence does not" do
      assert Characterization.expect_restart?(%{
               "expect_restart" => true,
               "await" => %{"positions" => 2}
             })

      refute Characterization.expect_restart?(%{})
    end

    test "a declaration without an await convergence outcome raises" do
      assert_raise RuntimeError, ~r/requires a declared convergence outcome/, fn ->
        Characterization.expect_restart?(%{"expect_restart" => true, "description" => "probe"})
      end
    end

    test "non-boolean values raise instead of silently declaring" do
      assert_raise ArgumentError, ~r/must be true or absent/, fn ->
        Characterization.expect_restart?(%{"expect_restart" => "yes", "description" => "probe"})
      end
    end
  end

  describe "canonical_payload/1" do
    test "scalar payloads stay untouched strings" do
      assert Characterization.canonical_payload("80") == "80"
      assert Characterization.canonical_payload("true") == "true"
      assert Characterization.canonical_payload("online") == "online"
    end

    test "JSON objects and arrays are stored decoded, their numbers as tokens" do
      assert Characterization.canonical_payload(~s({"b":1,"a":2})) ==
               %{"a" => %JsonNumber{token: "2"}, "b" => %JsonNumber{token: "1"}}

      assert Characterization.canonical_payload("[1,2]") ==
               [%JsonNumber{token: "1"}, %JsonNumber{token: "2"}]
    end

    test "a number keeps its notation" do
      plain = Characterization.canonical_payload(~s({"longitude":-0.000538}))
      exponent = Characterization.canonical_payload(~s({"longitude":-5.38e-4}))

      assert plain == %{"longitude" => %JsonNumber{token: "-0.000538"}}
      assert exponent == %{"longitude" => %JsonNumber{token: "-5.38e-4"}}

      assert {["longitude"], %JsonNumber{token: "-0.000538"}, %JsonNumber{token: "-5.38e-4"}} =
               Characterization.diff(plain, exponent)
    end

    test "digits inside strings are no numbers" do
      payload = ~s({"s":"-1e5 \\\" 2026.20.1","n":[1,-2.5E+3,{"x":0.0}],"t":true})

      assert Characterization.canonical_payload(payload) == %{
               "s" => ~s(-1e5 " 2026.20.1),
               "n" => [
                 %JsonNumber{token: "1"},
                 %JsonNumber{token: "-2.5E+3"},
                 %{"x" => %JsonNumber{token: "0.0"}}
               ],
               "t" => true
             }
    end

    test "invalid JSON that merely looks structural is kept verbatim" do
      assert Characterization.canonical_payload("{not json") == "{not json"
    end
  end

  describe "read_golden/1 and encode_golden/1" do
    test "a golden pins the notation of a JSON payload number" do
      recorded = %{
        "database" => %{"positions" => [%{"odometer" => 13000.000001}]},
        "mqtt" => %{
          "teslamate/cars/$car/location" => [
            Characterization.canonical_payload(~s({"latitude":51.476852,"longitude":-0.000538}))
          ]
        }
      }

      golden = recorded |> Characterization.encode_golden() |> Characterization.read_golden()

      assert golden == recorded
      assert Characterization.encode_golden(recorded) =~ ~s("longitude": -0.000538)

      exponent =
        put_in(recorded, ["mqtt", "teslamate/cars/$car/location"], [
          Characterization.canonical_payload(~s({"latitude":51.476852,"longitude":-5.38e-4}))
        ])

      assert {["mqtt", "teslamate/cars/$car/location", "[0]", "longitude"],
              %JsonNumber{token: "-0.000538"}, %JsonNumber{token: "-5.38e-4"}} =
               Characterization.diff(golden, exponent)
    end

    test "only the MQTT section is read as tokens" do
      golden = Characterization.read_golden(~s({"database":{"a":[1.5]},"mqtt":{"t":[{"n":1.5}]}}))

      assert golden == %{
               "database" => %{"a" => [1.5]},
               "mqtt" => %{"t" => [%{"n" => %JsonNumber{token: "1.5"}}]}
             }
    end
  end

  describe "canonical_order/1" do
    test "encodes with sorted keys at every depth" do
      encoded =
        %{"b" => 1, "a" => %{"d" => [%{"z" => 1, "y" => 2}], "c" => 2}}
        |> Characterization.canonical_order()
        |> Jason.encode!()

      assert encoded == ~s({"a":{"c":2,"d":[{"y":2,"z":1}]},"b":1})
    end
  end

  describe "mask_volatile/2" do
    test "identical values survive" do
      assert Characterization.mask_volatile(%{"a" => 1}, %{"a" => 1}) == %{"a" => 1}
    end

    test "differing values are masked" do
      assert Characterization.mask_volatile(%{"a" => 1}, %{"a" => 2}) == %{"a" => "<volatile>"}
    end

    test "keys are taken from both runs — a one-sided key is masked, not dropped" do
      assert Characterization.mask_volatile(%{"a" => 1}, %{"b" => 1}) ==
               %{"a" => "<volatile>", "b" => "<volatile>"}
    end

    test "number tokens are values: equal ones survive, differing ones are masked" do
      one = %JsonNumber{token: "1.0"}

      assert Characterization.mask_volatile(%{"a" => one}, %{"a" => one}) == %{"a" => one}

      assert Characterization.mask_volatile(%{"a" => one}, %{"a" => %JsonNumber{token: "1"}}) ==
               %{"a" => "<volatile>"}
    end

    test "lists of equal length mask element-wise, unequal length collapses" do
      assert Characterization.mask_volatile([1, 2], [1, 3]) == [1, "<volatile>"]
      assert Characterization.mask_volatile([1], [1, 2]) == "<volatile>"
    end
  end

  describe "refuse_unstable!/2" do
    test "a table or a topic that differs as a whole refuses the recording, naming it" do
      first = %{
        "database" => %{"cars" => [%{"id" => "car_1"}]},
        "mqtt" => %{"teslamate/cars/$car/state" => ["online"]}
      }

      table = %{first | "database" => %{"cars" => [%{"id" => "car_1"}, %{"id" => "car_2"}]}}
      topic = %{first | "mqtt" => %{"teslamate/cars/$car/state" => ["online", "asleep"]}}

      assert_raise RuntimeError,
                   ~r/^table cars differs structurally between the two record runs/,
                   fn ->
                     Characterization.refuse_unstable!(
                       Characterization.mask_volatile(first, table),
                       "probe"
                     )
                   end

      assert_raise RuntimeError,
                   ~r/^topic teslamate\/cars\/\$car\/state differs structurally/,
                   fn ->
                     Characterization.refuse_unstable!(
                       Characterization.mask_volatile(first, topic),
                       "probe"
                     )
                   end
    end

    test "a nested difference in the import section refuses the recording, naming its path" do
      run = fn state ->
        %{
          "database" => %{"cars" => []},
          "import" => %{"crash" => nil, "run" => "ok", "status" => %{"state" => state}}
        }
      end

      golden = Characterization.mask_volatile(run.("complete"), run.("error"))

      assert_raise RuntimeError,
                   ~r/^import\.status\.state differs between the two record runs/,
                   fn ->
                     Characterization.refuse_unstable!(golden, "probe")
                   end
    end
  end

  describe "Import.scenario!/1" do
    test "takes a directory under test/fixtures/import and a time zone" do
      assert %{path: path, timezone: "Etc/UTC"} =
               Import.scenario!(%{
                 "description" => "d",
                 "csv_import" => %{"directory" => "08_resilient", "timezone" => "Etc/UTC"}
               })

      assert path == Path.join(Import.import_fixtures_dir(), "08_resilient")
    end

    test "refuses event-list keys next to csv_import" do
      assert_raise ArgumentError, ~r/takes only description, csv_import, inject and seed/, fn ->
        Import.scenario!(%{
          "csv_import" => %{"directory" => "08_resilient", "timezone" => "Etc/UTC"},
          "events" => []
        })
      end
    end

    test "refuses a directory that is not one under test/fixtures/import" do
      for directory <- [
            "99_missing",
            "../import/08_resilient",
            "10_unstorable_session/012018.csv"
          ] do
        assert_raise ArgumentError, ~r/names a directory under test\/fixtures\/import/, fn ->
          Import.scenario!(%{
            "csv_import" => %{"directory" => directory, "timezone" => "Etc/UTC"}
          })
        end
      end
    end

    test "takes the injected faults of its closed set and refuses others" do
      spec = %{"directory" => "08_resilient", "timezone" => "Etc/UTC"}

      assert %{inject: :car_insert_error} =
               Import.scenario!(%{
                 "csv_import" => spec,
                 "inject" => "car_insert_error"
               })

      assert %{inject: nil} = Import.scenario!(%{"csv_import" => spec})

      assert_raise ArgumentError,
                   ~r/unsupported inject "kill" — allowed: "car_insert_error"/,
                   fn ->
                     Import.scenario!(%{"csv_import" => spec, "inject" => "kill"})
                   end
    end

    test "takes a seed of a car and its states, keyed by their schema fields" do
      spec = %{"directory" => "08_resilient", "timezone" => "Etc/UTC"}

      assert %{
               seed: %{
                 car: %{vin: "1YYSA1YYYFF08YYYY", vid: 1_111_111_111, eid: 42},
                 states: [%{state: "online", start_date: "2018-01-01T10:30:00Z"}]
               }
             } =
               Import.scenario!(%{
                 "csv_import" => spec,
                 "seed" => %{
                   "car" => %{"vin" => "1YYSA1YYYFF08YYYY", "vid" => 1_111_111_111, "eid" => 42},
                   "states" => [%{"state" => "online", "start_date" => "2018-01-01T10:30:00Z"}]
                 }
               })

      assert %{seed: nil} = Import.scenario!(%{"csv_import" => spec})
    end

    test "refuses a seed without its car or its states, or with another key" do
      spec = %{"directory" => "08_resilient", "timezone" => "Etc/UTC"}
      car = %{"vin" => "1YYSA1YYYFF08YYYY", "vid" => 1_111_111_111, "eid" => 42}
      states = [%{"state" => "online", "start_date" => "2018-01-01T10:30:00Z"}]

      for seed <- [
            %{"car" => car},
            %{"states" => states},
            %{"car" => car, "states" => states, "positions" => []},
            []
          ] do
        assert_raise ArgumentError, ~r/seed takes {"car": {...}, "states": \[...\]}/, fn ->
          Import.scenario!(%{"csv_import" => spec, "seed" => seed})
        end
      end
    end

    test "refuses empty seed states and seed fields outside the schemas" do
      spec = %{"directory" => "08_resilient", "timezone" => "Etc/UTC"}
      car = %{"vin" => "1YYSA1YYYFF08YYYY", "vid" => 1_111_111_111, "eid" => 42}
      state = %{"state" => "online", "start_date" => "2018-01-01T10:30:00Z"}

      assert_raise ArgumentError, ~r/seed.states takes a non-empty list of rows/, fn ->
        Import.scenario!(%{"csv_import" => spec, "seed" => %{"car" => car, "states" => []}})
      end

      assert_raise ArgumentError, ~r/unknown field "car_id" in seed.states/, fn ->
        Import.scenario!(%{
          "csv_import" => spec,
          "seed" => %{"car" => car, "states" => [Map.put(state, "car_id", 1)]}
        })
      end

      assert_raise ArgumentError, ~r/unknown field "settings_id" in seed.car/, fn ->
        Import.scenario!(%{
          "csv_import" => spec,
          "seed" => %{"car" => Map.put(car, "settings_id", 1), "states" => [state]}
        })
      end
    end

    test "refuses a missing time zone or an unknown key" do
      for spec <- [
            %{"directory" => "08_resilient"},
            %{"directory" => "08_resilient", "timezone" => "Etc/UTC", "files" => []}
          ] do
        assert_raise ArgumentError, ~r/csv_import takes/, fn ->
          Import.scenario!(%{"csv_import" => spec})
        end
      end
    end
  end

  describe "Import.scenario!/1 on the fixture root" do
    test "refuses an empty or a dot directory, which name the root itself" do
      for directory <- ["", "."] do
        assert_raise ArgumentError, ~r/names a directory under test\/fixtures\/import/, fn ->
          Import.scenario!(%{
            "csv_import" => %{"directory" => directory, "timezone" => "Etc/UTC"}
          })
        end
      end
    end
  end

  describe "Import.descendants/1" do
    test "finds a process started by a registered import, which proc_lib records by name" do
      name = :"characterization_probe_#{System.unique_integer([:positive])}"
      test_pid = self()

      parent =
        spawn_link(fn ->
          Process.register(self(), name)
          {:ok, child} = Agent.start_link(fn -> nil end)
          send(test_pid, {:probe_child, child})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:probe_child, child}
      assert child in Import.descendants(Import.import_identities(parent))
    end
  end

  describe "import replay invariants" do
    test "a crash after the status was read fails the replay (Import.assert_up!/2)" do
      import_pid = spawn(fn -> :ok end)
      ref = Process.monitor(import_pid)
      assert_receive {:DOWN, ^ref, :process, ^import_pid, _reason}

      assert_raise ExUnit.AssertionError,
                   ~r/the import went down after its status :complete was read/,
                   fn -> Import.assert_up!(ref, %Status{state: :complete}) end
    end
  end

  describe "Import.canonical_reason/1" do
    test "pins atoms by name and nil as nil" do
      assert Import.canonical_reason(:vehicle_changed) == "vehicle_changed"
      assert Import.canonical_reason(nil) == nil
    end

    test "pins an exception as module and message" do
      assert Import.canonical_reason(%RuntimeError{message: "Unsupported delimiter"}) ==
               %{"exception" => "RuntimeError", "message" => "Unsupported delimiter"}
    end

    test "omits the stacktrace of an exit reason, whose line numbers are not behaviour" do
      stacktrace = [{TeslaMate.Log, :close_drive, 1, [file: ~c"lib/teslamate/log.ex", line: 1]}]

      assert Import.canonical_reason({%RuntimeError{message: "boom"}, stacktrace}) ==
               %{"exception" => "RuntimeError", "message" => "boom", "stacktrace" => "<omitted>"}
    end

    test "refuses a reason outside its closed set, which could hold a pid or a reference" do
      for reason <- [{:shutdown, self()}, make_ref(), "message"] do
        assert_raise ArgumentError, ~r/outside the closed set canonical_reason\/1 pins/, fn ->
          Import.canonical_reason(reason)
        end
      end
    end
  end

  describe "diff/2" do
    test "equal structures diff to nil" do
      assert Characterization.diff(%{"a" => [1, %{"b" => 2}]}, %{"a" => [1, %{"b" => 2}]}) == nil
    end

    test "reports the path to the first divergence" do
      assert {["a", "[1]", "b"], 2, 3} =
               Characterization.diff(%{"a" => [1, %{"b" => 2}]}, %{"a" => [1, %{"b" => 3}]})
    end

    test "a masked position accepts any actual value" do
      assert Characterization.diff(%{"a" => "<volatile>"}, %{"a" => 42}) == nil
    end

    test "a key missing on either side is a divergence" do
      assert {["a"], 1, :__missing__} = Characterization.diff(%{"a" => 1}, %{})
      assert {["a"], :__missing__, 1} = Characterization.diff(%{}, %{"a" => 1})
    end
  end
end
