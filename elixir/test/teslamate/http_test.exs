defmodule TeslaMate.HTTPTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  setup do
    System.delete_env("NOMINATIM_API_HOST")

    on_exit(fn ->
      System.delete_env("NOMINATIM_PROXY")
      System.delete_env("NOMINATIM_API_HOST")
    end)

    :ok
  end

  test "no env -> nominatim has only size: 3" do
    System.delete_env("NOMINATIM_PROXY")
    pools = TeslaMate.HTTP.pools()
    assert pools["https://nominatim.openstreetmap.org"] == [size: 3]
  end

  test "valid http proxy -> nominatim has conn_opts" do
    System.put_env("NOMINATIM_PROXY", "http://127.0.0.1:7890")
    pools = TeslaMate.HTTP.pools()

    assert pools["https://nominatim.openstreetmap.org"] ==
             [size: 3, conn_opts: [proxy: {:http, "127.0.0.1", 7890, []}]]
  end

  test "invalid scheme -> fallback to no proxy and logs warning" do
    log =
      capture_log(fn ->
        System.put_env("NOMINATIM_PROXY", "socks5://127.0.0.1:1080")
        pools = TeslaMate.HTTP.pools()
        assert pools["https://nominatim.openstreetmap.org"] == [size: 3]
      end)

    assert log =~ "unsupported scheme"
    assert log =~ "fallback: no proxy"
  end

  test "NOMINATIM_API_HOST -> the nominatim pool is that host's, with the proxy" do
    System.put_env("NOMINATIM_API_HOST", "http://nominatim:8080")
    System.put_env("NOMINATIM_PROXY", "http://127.0.0.1:7890")
    pools = TeslaMate.HTTP.pools()

    assert pools["http://nominatim:8080"] ==
             [size: 3, conn_opts: [proxy: {:http, "127.0.0.1", 7890, []}]]

    refute Map.has_key?(pools, "https://nominatim.openstreetmap.org")
  end

  test "NOMINATIM_API_HOST empty -> the public server, as when unset" do
    System.put_env("NOMINATIM_API_HOST", "")
    pools = TeslaMate.HTTP.pools()

    assert pools["https://nominatim.openstreetmap.org"] == [size: 3]
  end

  test "NOMINATIM_API_HOST without a scheme -> an error that names the variable" do
    System.put_env("NOMINATIM_API_HOST", "nominatim:8080")

    error = assert_raise ArgumentError, fn -> TeslaMate.HTTP.pools() end
    assert error.message =~ "NOMINATIM_API_HOST"
    assert error.message =~ "nominatim:8080"
  end
end
