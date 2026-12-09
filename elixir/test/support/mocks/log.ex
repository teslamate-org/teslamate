defmodule LogMock do
  use GenServer

  defstruct [
    :pid,
    :last_update,
    :current_state,
    drive_positions: [],
    terrain_elevation_drives: []
  ]

  alias __MODULE__, as: State

  alias TeslaMate.Log.{Drive, ChargingProcess, Update, Car, Position}
  alias TeslaMate.Log

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  def start_state(name, car, state, opts) do
    GenServer.call(name, {:start_state, car, state, opts})
  end

  def get_current_state(name, car), do: GenServer.call(name, {:get_current_state, car})

  def start_drive(name, car, %DateTime{} = start_date),
    do: GenServer.call(name, {:start_drive, car, start_date})

  def close_drive(name, drive), do: GenServer.call(name, {:close_drive, drive})
  def update_drive(name, drive, attrs), do: GenServer.call(name, {:update_drive, drive, attrs})

  def start_update(name, car, opts), do: GenServer.call(name, {:start_update, car, opts})
  def cancel_update(name, update), do: GenServer.call(name, {:cancel_update, update})

  def finish_update(name, update, vsn, opts) do
    GenServer.call(name, {:finish_update, update, vsn, opts})
  end

  def get_latest_update(name, car) do
    GenServer.call(name, {:get_latest_update, car})
  end

  def insert_missed_update(name, car, vsn, opts) do
    GenServer.call(name, {:insert_missed_update, car, vsn, opts})
  end

  def start_charging_process(name, car, position_attrs, %DateTime{} = start_date, opts \\ []) do
    GenServer.call(name, {:start_charging_process, car, position_attrs, start_date, opts})
  end

  def complete_charging_process(name, cproc) do
    GenServer.call(name, {:complete_charging_process, cproc})
  end

  def insert_position(name, car_or_drive, attrs) do
    GenServer.call(name, {:insert_position, car_or_drive, attrs})
  end

  def insert_charge(name, cproc, attrs) do
    GenServer.call(name, {:insert_charge, cproc, attrs})
  end

  def get_terrain_elevation_drives(name, opts) do
    GenServer.call(name, {:get_terrain_elevation_drives, opts})
  end

  def get_positions_without_elevation(name, drive_id) do
    GenServer.call(name, {:get_positions_without_elevation, drive_id})
  end

  def add_terrain_elevation(name, drive_id, elevations, status, opts) do
    GenServer.call(name, {:add_terrain_elevation, drive_id, elevations, status, opts})
  end

  def update_car(name, car, attrs, opts) do
    GenServer.call(name, {:update_car, car, attrs, opts})
  end

  def get_latest_position(name, car) do
    GenServer.call(name, {:get_latest_position, car})
  end

  # Callbacks

  @impl true
  def init(opts) do
    state = %State{
      pid: Keyword.fetch!(opts, :pid),
      last_update: Keyword.fetch!(opts, :last_update),
      terrain_elevation_drives: Keyword.get(opts, :terrain_elevation_drives, [])
    }

    {:ok, state}
  end

  # Mirrors the production contract (Log.start_state/3): a state that does
  # not change keeps its open row — the date of the first call — and a
  # changed state opens a row dated with the given date.
  @impl true
  def handle_call({:start_state, _car, s, opts} = action, _from, %State{pid: pid} = state) do
    send(pid, action)

    row =
      case state.current_state do
        %Log.State{state: ^s} = row -> row
        _ -> %Log.State{state: s, start_date: Keyword.get(opts, :date) || DateTime.utc_now()}
      end

    {:reply, {:ok, row}, %State{state | current_state: row}}
  end

  def handle_call({:get_current_state, _}, _from, state) do
    {:reply, {:ok, %Log.State{state: :online, start_date: DateTime.from_unix!(0)}}, state}
  end

  def handle_call({:insert_position, car_or_drive, attrs} = action, _from, %State{} = state) do
    send(state.pid, action)
    position = struct!(Log.Position, attrs)

    state =
      case car_or_drive do
        %Drive{} -> %State{state | drive_positions: state.drive_positions ++ [position]}
        %Car{} -> state
      end

    {:reply, {:ok, position}, state}
  end

  def handle_call({:insert_charge, _, _attrs} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, %Log.Charge{id: 222}}, state}
  end

  # Mirrors the production contract (Log.start_charging_process/4): the
  # charging process is dated with the given start date.
  def handle_call(
        {:start_charging_process, _car, _position, start_date, _opts} = action,
        _from,
        %State{pid: pid} = state
      ) do
    send(pid, action)

    {:reply,
     {:ok,
      %ChargingProcess{
        id: 99,
        start_date: start_date,
        address: nil,
        geofence: nil
      }}, state}
  end

  def handle_call(
        {:complete_charging_process, %ChargingProcess{} = cproc} = action,
        _from,
        %State{} = state
      ) do
    send(state.pid, action)
    new_cproc = %{cproc | charge_energy_added: 45, end_date: DateTime.utc_now()}
    {:reply, {:ok, new_cproc}, state}
  end

  # Mirrors the production contract (Log.start_drive/2): the drive is dated
  # with the given start date.
  def handle_call({:start_drive, _car, start_date} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    drive = %Drive{id: 111, start_date: start_date}
    {:reply, {:ok, drive}, %State{state | drive_positions: []}}
  end

  # Mirrors the production contract (Log.close_drive/1): a drive with fewer
  # than two positions is deleted, any other is handed back with its first
  # and last position.
  def handle_call({:close_drive, _drive} = action, _from, %State{pid: pid} = state) do
    send(pid, action)

    drive =
      case state.drive_positions do
        [_, _ | _] = positions ->
          %Drive{
            duration_min: 10,
            distance: 20.0,
            start_position: List.first(positions),
            end_position: List.last(positions)
          }

        _ ->
          Ecto.put_meta(%Drive{duration_min: 0, distance: 0.0}, state: :deleted)
      end

    {:reply, {:ok, drive}, state}
  end

  def handle_call({:update_drive, drive, attrs} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, struct!(drive, attrs)}, state}
  end

  def handle_call({:start_update, _car, _} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, %Update{id: 111}}, state}
  end

  def handle_call({:cancel_update, _update} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, %Update{}}, state}
  end

  def handle_call({:finish_update, _, _, _} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, %Update{}}, state}
  end

  def handle_call({:get_latest_update, _car}, _from, %State{last_update: update} = state) do
    {:reply, update, state}
  end

  def handle_call({:insert_missed_update, _, _, _} = action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, {:ok, %Update{}}, state}
  end

  # Mirrors the production contract of a Terrain repair pass: the declared
  # drives, as {%{id, end_date, queued}, positions} in order
  # (Log.get_terrain_elevation_drives/1), each with the positions it lacks
  # the elevation for (Log.get_positions_without_elevation/1).
  def handle_call({:get_terrain_elevation_drives, _opts}, _from, %State{} = state) do
    send(state.pid, :get_terrain_elevation_drives)
    {:reply, Enum.map(state.terrain_elevation_drives, &elem(&1, 0)), state}
  end

  def handle_call({:get_positions_without_elevation, drive_id} = action, _from, state) do
    send(state.pid, action)

    {_drive, positions} =
      Enum.find(state.terrain_elevation_drives, &match?({%{id: ^drive_id}, _}, &1))

    {:reply, positions, state}
  end

  def handle_call({:update_car, car, attrs, _opts} = _action, _from, %State{pid: _pid} = state) do
    result =
      car
      |> Car.changeset(attrs)
      |> Ecto.Changeset.apply_changes()

    {:reply, {:ok, result}, state}
  end

  def handle_call({:get_latest_position, _car}, _from, state) do
    {:reply, %Position{latitude: 0.0, longitude: 0.0}, state}
  end

  def handle_call(action, _from, %State{pid: pid} = state) do
    send(pid, action)
    {:reply, :ok, state}
  end
end
