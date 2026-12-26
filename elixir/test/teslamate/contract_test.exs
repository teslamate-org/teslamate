defmodule TeslaMate.ContractTest do
  use TeslaMate.DataCase, async: false

  alias TeslaMate.Contract
  alias TeslaMate.Contract.{Database, Http, Timers}

  @moduletag :capture_log

  test "every contract has a driver and every driver a contract" do
    assert Contract.subjects() == Contract.drivers()
  end

  test "the contract files are well-formed" do
    assert Contract.format_errors() == []
  end

  describe "the harness" do
    test "names what is wrong with a contract file" do
      kase = %{"name" => "a", "given" => %{}, "expect" => %{}}

      assert Contract.format_errors("s", %{"cases" => []}) == ["s: no cases"]
      assert Contract.format_errors("s", %{"cases" => [kase, kase]}) == ["s: two cases a"]

      assert Contract.format_errors("s", %{"cases" => [Map.put(kase, "skip", true)]}) ==
               [~s(s, a: unknown key "skip")]
    end

    test "expects a crash only where a case pins it with its issue" do
      crash = %{"name" => "a", "given" => %{}, "expect" => %{"crash" => "ArgumentError"}}
      errors = &Contract.format_errors("s", %{"cases" => [&1]})

      assert errors.(crash) == ["s, a: a crash without pins"]
      assert errors.(Map.put(crash, "pins", "#1234: raises")) == []

      assert errors.(Map.put(crash, "pins", "a known bug")) ==
               ["s, a: pins names no issue, as in #1234: ..."]
    end

    test "refuses keys of given that the driver does not know" do
      assert Contract.take!(%{"a" => 1}, ["a"], ["b"]) == [1, nil]

      assert_raise ArgumentError, "unknown keys in given: c", fn ->
        Contract.take!(%{"a" => 1, "c" => 2}, ["a"], ["b"])
      end
    end

    test "raises for a request without a response and for a response without a request" do
      assert_raise RuntimeError, ~r/no response left for the request/, fn ->
        Http.answer([], fn -> TeslaApi.get("https://example.com") end)
      end

      assert_raise RuntimeError, ~r/1 of the responses were not asked for/, fn ->
        Http.answer([%{"status" => 200}], fn -> :ok end)
      end
    end

    test "lists every change of the database, by label" do
      highest_ids =
        Database.seed!(%{
          "geofences" => [
            %{"id" => "geofences_1", "name" => "A", "latitude" => 1, "longitude" => 2},
            %{"id" => "geofences_2", "name" => "B", "latitude" => 1, "longitude" => 2}
          ]
        })

      before = Database.snapshot(highest_ids)
      assert Database.changes(before, Database.snapshot(highest_ids)) == %{}

      Repo.query!("UPDATE geofences SET radius = 30 WHERE name = 'A'")
      Repo.query!("DELETE FROM geofences WHERE name = 'B'")

      Repo.query!("""
      INSERT INTO geofences (name, latitude, longitude, inserted_at, updated_at)
      VALUES ('C', 3, 4.5, now(), now())
      """)

      assert Database.changes(before, Database.snapshot(highest_ids)) == %{
               "geofences" => %{
                 "inserted" => [
                   %{
                     "id" => "new_geofences_1",
                     "name" => "C",
                     "latitude" => 3.0,
                     "longitude" => 4.5,
                     "radius" => 25,
                     "billing_type" => "per_kwh"
                   }
                 ],
                 "updated" => %{"geofences_1" => %{"radius" => 30}},
                 "deleted" => ["geofences_2"]
               }
             }
    end

    test "accepts messages logged at the same time in every order that keeps each list's own" do
      order = &Contract.order_logs(%{"logs" => &1}, ["a", %{"at_the_same_time" => &2}, "z"])
      lists = [["b", "c"], ["d"]]
      ordered = %{"logs" => ["a", %{"at_the_same_time" => lists}, "z"]}

      for logs <- [~w(a b c d z), ~w(a b d c z), ~w(a d b c z)] do
        assert order.(logs, lists) == ordered
      end

      for logs <- [~w(a c b d z), ~w(b a c d z), ~w(a b c z), ~w(a b c d d z)] do
        assert order.(logs, lists) == %{"logs" => logs}
      end
    end

    test "reads the timers a process sets" do
      {agent, timers} =
        Timers.set_by(fn ->
          start_supervised!({Agent, fn -> Process.send_after(self(), :later, 60_000) end})
        end)

      assert timers == [%{ms: 60_000, message: :later}]

      Timers.record(agent, fn set_timers ->
        assert set_timers.() == []
        Agent.update(agent, fn _ -> :timer.send_interval(30_000, :again) end)
        assert set_timers.() == [{agent, %{ms: 30_000, message: :again, repeats: true}}]
        assert set_timers.() == []
      end)
    end

    test "refuses tables and labels it does not know" do
      assert_raise ArgumentError, "unknown tables: trips", fn ->
        Database.seed!(%{"trips" => []})
      end

      assert_raise ArgumentError, ~r/not an id label: "7"/, fn -> Database.id!("7") end
    end
  end

  for {kase, index} <- Enum.with_index(Contract.cases()) do
    @tag contract: kase.subject
    test "#{kase.subject}: #{kase.name}" do
      Contract.cases() |> Enum.at(unquote(index)) |> Contract.check()
    end
  end
end
