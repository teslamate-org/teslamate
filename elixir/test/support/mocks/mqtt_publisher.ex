defmodule MqttPublisherMock do
  use GenServer

  defstruct [:pid, responses: %{}, unanswered: 0]
  alias __MODULE__, as: State

  # API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  def publish(name, topic, msg, opts), do: GenServer.call(name, {:publish, topic, msg, opts})

  # The next message of the topic gets no answer.
  def ignore_next(name, topic), do: GenServer.call(name, {:ignore_next, topic})
  def unanswered(name), do: GenServer.call(name, :unanswered)

  # Callbacks

  @impl true
  def init(opts) do
    {:ok,
     %State{
       pid: Keyword.fetch!(opts, :pid),
       responses: Keyword.get(opts, :responses, %{})
     }}
  end

  @impl true
  def handle_call(
        {:publish, topic, _msg, _opts} = action,
        _from,
        %State{pid: pid, responses: responses} = state
      ) do
    send(pid, {MqttPublisherMock, action})

    {response, responses} =
      case Map.get(responses, topic, []) do
        [response | rest] -> {response, Map.put(responses, topic, rest)}
        [] -> {:ok, responses}
      end

    case response do
      :no_answer ->
        {:noreply, %{state | responses: responses, unanswered: state.unanswered + 1}}

      response ->
        {:reply, response, %{state | responses: responses}}
    end
  end

  def handle_call({:ignore_next, topic}, _from, %State{} = state) do
    {:reply, :ok,
     %{state | responses: Map.put(state.responses, topic, [:no_answer]), unanswered: 0}}
  end

  def handle_call(:unanswered, _from, %State{unanswered: unanswered} = state) do
    {:reply, unanswered, state}
  end
end
