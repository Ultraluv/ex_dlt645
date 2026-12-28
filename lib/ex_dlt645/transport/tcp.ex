defmodule ExDlt645.Transport.Tcp do
  @moduledoc """
  TCP socket transport implementation for DL/T 645.

  Connects to a remote serial-to-Ethernet gateway (such as DTU or network meter)
  over raw TCP socket.
  """

  @behaviour ExDlt645.Transport

  use GenServer

  alias ExDlt645.Telemetry

  defstruct socket: nil,
            owner: nil,
            session: nil,
            target: nil,
            active: false,
            framing: nil,
            framing_state: nil,
            rx_buffer: <<>>,
            waiting_reader: nil

  @impl true
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl true
  def open(pid, target, opts) do
    GenServer.call(pid, {:open, target, opts}, 10_000)
  end

  @impl true
  def close(pid) do
    GenServer.call(pid, :close)
  end

  @impl true
  def write(pid, data) when is_binary(data) do
    GenServer.call(pid, {:write, data})
  end

  @impl true
  def read(pid, timeout) do
    GenServer.call(pid, {:read, timeout}, :infinity)
  end

  @impl true
  def flush(pid, direction \\ :receive) do
    GenServer.call(pid, {:flush, direction})
  end

  @impl true
  def configure(pid, opts) do
    GenServer.call(pid, {:configure, opts})
  end

  @impl true
  def stop(pid) do
    GenServer.stop(pid)
  end

  # Callbacks

  @impl true
  def init(_opts), do: {:ok, %__MODULE__{}}

  @impl true
  def handle_call({:open, target, opts}, {caller, _ref}, %__MODULE__{} = state) do
    {host, port} = resolve_host_port(target, opts)
    timeout = Keyword.get(opts, :timeout, 5_000)
    active = Keyword.get(opts, :active, false)
    {framing_mod, framing_state} = init_framing(opts[:framing])

    # Connect to TCP server
    case :gen_tcp.connect(host, port, [:binary, active: true, packet: :raw], timeout) do
      {:ok, socket} ->
        if state.socket, do: :gen_tcp.close(state.socket)
        interrupt_reader(state, :closed, :reopen)

        new_state = %__MODULE__{
          state
          | socket: socket,
            owner: caller,
            session: opts[:transport_session],
            target: {host, port},
            active: active,
            framing: framing_mod,
            framing_state: framing_state,
            waiting_reader: nil,
            rx_buffer: <<>>
        }

        {:reply, :ok, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, %__MODULE__{socket: socket} = state) do
    if socket, do: :gen_tcp.close(socket)
    interrupt_reader(state, :closed, :local_close)
    {:reply, :ok, %__MODULE__{state | socket: nil, rx_buffer: <<>>, waiting_reader: nil}}
  end

  def handle_call({:write, data}, _from, %__MODULE__{socket: socket} = state) do
    if socket do
      case :gen_tcp.send(socket, data) do
        :ok -> {:reply, :ok, state}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :closed}, state}
    end
  end

  def handle_call({:read, timeout}, {pid, _} = from, state) do
    cond do
      state.rx_buffer != <<>> ->
        data = state.rx_buffer
        {:reply, {:ok, data}, %{state | rx_buffer: <<>>}}

      state.socket == nil ->
        {:reply, {:error, :closed}, state}

      state.waiting_reader != nil ->
        {:reply, {:error, :busy}, state}

      timeout <= 0 ->
        {:reply, {:ok, ""}, state}

      true ->
        ref = Process.monitor(pid)
        timer = Process.send_after(self(), {:read_timeout, ref}, timeout)
        {:noreply, %{state | waiting_reader: {from, ref, timer}}}
    end
  end

  def handle_call({:flush, direction}, _from, state) do
    new_fstate =
      if state.framing && function_exported?(state.framing, :flush, 2) do
        state.framing.flush(direction, state.framing_state)
      else
        state.framing_state
      end

    {:reply, :ok, %{state | rx_buffer: <<>>, framing_state: new_fstate}}
  end

  def handle_call({:configure, opts}, _from, state) do
    new_state =
      if Keyword.has_key?(opts, :framing) do
        {framing_mod, framing_state} = init_framing(opts[:framing])
        %{state | framing: framing_mod, framing_state: framing_state}
      else
        state
      end

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_info({:tcp, socket, data}, %{socket: socket} = state) do
    if state.active do
      new_state = dispatch_active_data(state, data)
      {:noreply, new_state}
    else
      new_buffer = state.rx_buffer <> data

      case state.waiting_reader do
        {from, ref, timer} ->
          Process.cancel_timer(timer)
          Process.demonitor(ref, [:flush])
          GenServer.reply(from, {:ok, new_buffer})
          {:noreply, %{state | rx_buffer: <<>>, waiting_reader: nil}}

        nil ->
          {:noreply, %{state | rx_buffer: new_buffer}}
      end
    end
  end

  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    disconnect(state, :peer_closed, :closed)
  end

  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    disconnect(state, :io_error, reason)
  end

  def handle_info({:read_timeout, ref}, state) do
    case state.waiting_reader do
      {from, ^ref, _timer} ->
        Process.demonitor(ref, [:flush])
        GenServer.reply(from, {:ok, ""})
        {:noreply, %{state | waiting_reader: nil}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{waiting_reader: {_, ref, timer}} = state
      ) do
    Process.cancel_timer(timer)
    {:noreply, %{state | waiting_reader: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.socket, do: :gen_tcp.close(state.socket)
    interrupt_reader(state, :closed, :shutdown)
    :ok
  end

  # Helpers

  defp resolve_host_port(target, opts) do
    host =
      opts[:ip] || opts[:host] ||
        (is_binary(target) && parse_tcp_url(target) |> elem(0)) ||
        {127, 0, 0, 1}

    port =
      opts[:port] || opts[:tcp_port] ||
        (is_binary(target) && parse_tcp_url(target) |> elem(1)) ||
        10001

    {host, port}
  end

  defp parse_tcp_url("tcp://" <> rest) do
    case rest do
      "[" <> ipv6_rest ->
        case String.split(ipv6_rest, "]", parts: 2) do
          [host, ":" <> port_str] ->
            {String.to_charlist(host), String.to_integer(port_str)}

          [host, ""] ->
            {String.to_charlist(host), 10001}

          _ ->
            {~c"127.0.0.1", 10001}
        end

      _ ->
        case String.split(rest, ":", parts: 2) do
          [h, p] -> {String.to_charlist(h), String.to_integer(p)}
          [h] -> {String.to_charlist(h), 10001}
        end
    end
  end

  defp parse_tcp_url(_), do: {~c"127.0.0.1", 10001}

  defp init_framing({mod, args}) when is_atom(mod) do
    case mod.init(args) do
      {:ok, framing_state} -> {mod, framing_state}
      _ -> {nil, nil}
    end
  end

  defp init_framing(_), do: {nil, nil}

  defp dispatch_active_data(%{framing: nil} = state, data) do
    send_to_owner(state.owner, data)
    state
  end

  defp dispatch_active_data(%{framing: mod, framing_state: fstate} = state, data) do
    case mod.remove_framing(data, fstate) do
      {:ok, messages, new_fstate} ->
        for msg <- messages, do: send_to_owner(state.owner, msg)
        %{state | framing_state: new_fstate}

      {:in_frame, _messages, new_fstate} ->
        %{state | framing_state: new_fstate}

      _ ->
        state
    end
  end

  defp send_to_owner(owner, term) when is_pid(owner) do
    send(owner, {:circuits_uart, :tcp, term})
  end

  defp send_to_owner(_owner, _term), do: :ok

  defp disconnect(state, trigger, reason) do
    :gen_tcp.close(state.socket)
    interrupt_reader(state, reason, trigger)

    if state.active and is_pid(state.owner) and trigger == :peer_closed do
      send(state.owner, {:tcp_closed, self()})
    end

    if is_pid(state.owner) do
      send(state.owner, {:ex_dlt645_transport, self(), state.session, trigger, reason})
    end

    {:noreply, %{state | socket: nil, waiting_reader: nil}}
  end

  defp interrupt_reader(%{waiting_reader: {from, ref, timer}} = state, reason, trigger) do
    Process.cancel_timer(timer)
    Process.demonitor(ref, [:flush])
    GenServer.reply(from, {:error, reason})

    Telemetry.emit([:transport, :read_interrupted], %{count: 1}, %{
      transport: :tcp,
      transport_pid: self(),
      owner_pid: state.owner,
      reason: reason,
      trigger: trigger
    })
  end

  defp interrupt_reader(_state, _reason, _trigger), do: :ok
end
