defmodule TeslaMate.LogMessagesTest do
  use ExUnit.Case, async: false

  alias TeslaApi.Vehicle
  alias TeslaMate.LogMessages

  @moduletag :capture_log

  # Logs two messages and needs no process.
  defp log, do: TeslaMate.HTTP.pools()

  @logged [
    "[info] [proxy] read NOMINATIM_PROXY=nil",
    "[info] [proxy] NOMINATIM_PROXY unset -> fallback: no proxy"
  ]

  describe "capture/1" do
    test "returns the result and what TeslaMate logs, with its level and in order" do
      assert LogMessages.capture(fn _capture ->
               log()
               :result
             end) == {:result, @logged}
    end

    test "leaves out what others log, the test support included" do
      require Logger

      assert {_result, []} =
               LogMessages.capture(fn _capture ->
                 Logger.error("logged by a test")
                 :logger.error("logged by OTP")
               end)
    end

    test "counts a message of an event that is repeated once, and one of another event again" do
      {_result, messages} =
        LogMessages.capture(fn capture ->
          for event <- [1, 2, 2, 2] do
            LogMessages.mark(capture, event)
            log()
          end
        end)

      assert messages == @logged ++ @logged
    end

    test "adds the messages of another TeslaMate where they arrive" do
      {_result, messages} =
        LogMessages.capture(fn _capture ->
          log()
          LogMessages.add(["[info] from elsewhere"])
        end)

      assert messages == @logged ++ ["[info] from elsewhere"]
    end
  end

  describe "name/1" do
    test "names structs, maps, processes and references" do
      assert LogMessages.name("before %{a: %{b: \"}\"}} after") == "before $map after"
      assert LogMessages.name(inspect(%Vehicle{})) == "$TeslaApi.Vehicle"
      assert LogMessages.name("{:error, #{inspect(self())}}") == "{:error, $PID}"
      assert LogMessages.name(inspect([make_ref(), :down, 7])) == "[$Reference, :down, 7]"
    end

    test "names a stacktrace, printed and inspected" do
      assert LogMessages.name("** (KeyError)\n    (teslamate 1.0.0) lib/a.ex:1: A.b/1\n") ==
               "** (KeyError)\n$stacktrace"

      assert LogMessages.name("{:x, [{A, :b, 1, [file: ~c\"a.ex\", line: 1]}]}") ==
               "{:x, $stacktrace}"
    end

    test "names the duration of a request and what the libraries say" do
      assert LogMessages.name("GET https://a.b -> 200 (12.345 ms)") ==
               "GET https://a.b -> 200 ($n ms)"

      assert LogMessages.name("Failed: Postgrex expected an integer in 1..2, got 3.") ==
               "Failed: $database_error"
    end

    test "leaves everything else as it is" do
      for message <- ["Driving / Ended / 1 km – 2 min", "a < b, 50 % {", "\"%{\" is no map"] do
        assert LogMessages.name(message) == message
      end
    end
  end
end
