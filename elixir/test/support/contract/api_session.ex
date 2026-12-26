defmodule TeslaMate.Contract.ApiSession do
  @moduledoc """
  The session with Tesla's API: which tokens it uses, when it renews them and
  when it gives up.

  `given`: `stored` are the tokens in the database when TeslaMate starts, or
  null, encrypted with another `ENCRYPTION_KEY` if `other_key` is true and there
  twice if `twice` is true; `steps` run one after the other on the started session:

    * `{"get_vehicle": <id>}` — a poll
    * `{"get_vehicle_data": <id>}` — a poll for all data
    * `{"renew": true}` — the time to renew the tokens has come
    * `{"list_vehicles": true}` — the account's vehicles
    * `{"sign_in": {"access", "refresh"}}`
    * `{"sign_out": true}`

  A renewal the session starts on its own, after a rejected token, is over
  before the next step.

  The result lists the outcome of each step, whether the session is
  `signed_in` at the end and the tokens `stored` then, `"unreadable"` if they
  cannot be decrypted. The outcome of `renew` is the time until the next
  renewal. If TeslaMate does not start with these tokens, the result is
  `{"refused": <message>}`.
  """
  @behaviour TeslaMate.Contract

  import ExUnit.Callbacks, only: [start_supervised: 1, start_supervised!: 1, stop_supervised: 1]

  alias TeslaMate.{Api, Auth, Contract, Repo}
  alias TeslaMate.Auth.Tokens

  @name __MODULE__

  @impl true
  def run(given) do
    [stored, steps, other_key?, twice?] =
      Contract.take!(given, ["stored", "steps"], ["other_key", "twice"])

    if other_key?, do: store_with_another_key(stored)
    start_supervised!(TeslaMate.Vault)
    vehicles = Module.concat(@name, Vehicles)
    start_supervised!({VehiclesMock, name: vehicles, pid: self()})

    if stored && !other_key? do
      :ok = Auth.save(%{token: stored["access"], refresh_token: stored["refresh"]})
    end

    # The table allows it, TeslaMate itself never stores a second pair.
    if twice?, do: Repo.insert!(Tokens.changeset(%Tokens{}, stored))

    case start_supervised({Api, name: @name, vehicles: {VehiclesMock, vehicles}}) do
      {:ok, _session} -> run_steps(steps)
      {:error, {{%RuntimeError{message: message}, _stacktrace}, _child}} -> %{refused: message}
    end
  end

  defp run_steps(steps) do
    outcomes =
      for step <- steps do
        outcome = step(Enum.to_list(step))
        # Handled after a renewal the step has sent to the session.
        :sys.get_state(@name)
        outcome
      end

    %{steps: outcomes, signed_in: Api.signed_in?(@name), stored: tokens(Auth.get_tokens())}
  end

  defp step([{"get_vehicle", id}]), do: @name |> Api.get_vehicle(id) |> outcome()

  defp step([{"get_vehicle_data", id}]),
    do: @name |> Api.get_vehicle_with_state(id) |> outcome()

  defp step([{"renew", true}]) do
    send(@name, :refresh_auth)

    case :sys.get_state(@name).refresh_timer do
      nil -> %{next_in_s: nil}
      timer -> %{next_in_s: round(Process.read_timer(timer) / 1000)}
    end
  end

  defp step([{"list_vehicles", true}]), do: @name |> Api.list_vehicles() |> outcome()
  defp step([{"sign_out", true}]), do: @name |> Api.sign_out() |> outcome()

  defp step([{"sign_in", %{"access" => access, "refresh" => refresh}}]),
    do: @name |> Api.sign_in(%Tokens{access: access, refresh: refresh}) |> outcome()

  defp outcome(:ok), do: "ok"
  defp outcome({:ok, vehicles}) when is_list(vehicles), do: %{ok: Enum.map(vehicles, & &1.id)}
  defp outcome({:ok, %TeslaApi.Vehicle{id: id}}), do: %{ok: id}
  defp outcome({:error, %TeslaApi.Error{reason: reason}}), do: %{error: reason}
  defp outcome({:error, reason}), do: %{error: reason}
  defp outcome({:error, reason, seconds}), do: %{error: reason, retry_after: seconds}

  @doc "Stores tokens as if `ENCRYPTION_KEY` had another value then."
  def store_with_another_key(stored) do
    config = Application.get_env(:teslamate, TeslaMate.Vault)
    Application.put_env(:teslamate, TeslaMate.Vault, Keyword.put(config, :key, "another key"))
    start_supervised!(TeslaMate.Vault)
    :ok = Auth.save(%{token: stored["access"], refresh_token: stored["refresh"]})
    :ok = stop_supervised(TeslaMate.Vault)
    Application.put_env(:teslamate, TeslaMate.Vault, config)
  end

  defp tokens(nil), do: nil
  defp tokens(%Tokens{access: :error, refresh: :error}), do: "unreadable"
  defp tokens(%Tokens{access: access, refresh: refresh}), do: %{access: access, refresh: refresh}
end
