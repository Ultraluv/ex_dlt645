defmodule ExDlt645.TcpServer do
  @moduledoc """
  DL/T 645-2007 TCP Server (Listener Slave) GenServer.

  Listens on a TCP host/port and serves one or more concurrent DL/T 645 masters
  (such as `ExDlt645.Master` configured with `"tcp://host:port"`). Each connected
  client maintains an independent `ExDlt645.Framer` stream buffer while sharing
  the meter's data model, address, and write-security policies with
  `ExDlt645.Slave`.
  """

  use GenServer

  alias ExDlt645.{Codec, DataId, Frame, Framer, Slave, Telemetry}

  defstruct address: "000000000001",
            ip: {127, 0, 0, 1},
            port: 0,
            listen_socket: nil,
            acceptor_pid: nil,
            status: :closed,
            max_clients: 16,
            idle_timeout_ms: :infinity,
            rx_framing_timeout: 500,
            clients: %{},
            callback_monitors: %{},
            preamble_count: 4,
            max_frame_data_bytes: 196,
            allow_write_address: true,
            write_mode: :memory,
            write_callback: nil,
            password: nil,
            operator_code: nil,
            telemetry_context: %{},
            data: %{}

  @type server_ref :: pid() | atom()

  # =========================================================================
  # Client API
  # =========================================================================

  @doc """
  Starts a DL/T 645 TCP Server GenServer.

  ## Parameters
  - `:host` / `:ip` - Bind IPv4/IPv6 address tuple or string, including `"localhost"` (default `{127, 0, 0, 1}`).
  - `:port` - TCP port to listen on (`0` for ephemeral port, default `0`).
  - `:backlog` - TCP listen backlog (default `16`).
  - `:max_clients` - Maximum concurrent TCP clients (default `16`).
  - `:idle_timeout_ms` - Per-client idle disconnect timeout in ms or `:infinity` (default `:infinity`).
  - `:rx_framing_timeout` - Per-client framer resync timeout in ms (default `500`).
  - `:address` - 12-digit meter address string (default `"000000000001"`).
  - `:data` - Map of initial data items `%{di => value}`.
  - `:preamble_count` - Number of `0xFE` preamble bytes on response frames (`0..4`, default `4`).
  - `:max_frame_data_bytes` - Maximum payload bytes per `0x11`/`0x12` response frame before auto-chunking (`1..196`, default `196`).
  - `:allow_write_address` - Whether `0x15` write-address requests are allowed (default `true`).
  - `:write_mode` - Handling mode for `0x14` write-data requests: `:memory` (default), `:read_only`,
    or `:callback`.
  - `:write_callback` - 1-arity callback invoked in `:callback` mode.
  - `:password` - Optional 4-byte binary required for `0x14` write requests when set.
  - `:operator_code` - Optional 4-byte binary required for `0x14` write requests when set.
  - `:telemetry_context` - Optional map/keyword list merged into all server telemetry events
    without overwriting native library metadata fields.
  """
  @spec start_link(keyword(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(params, gen_opts \\ []) do
    GenServer.start_link(__MODULE__, params, gen_opts)
  end

  @doc "Stops the TCP Server GenServer and closes all client and listening sockets."
  @spec stop(server_ref()) :: :ok
  def stop(pid), do: GenServer.stop(pid)

  @doc "Sets the value for a given Data Identifier in the meter's internal state."
  @spec set_value(server_ref(), non_neg_integer() | binary() | String.t(), term()) :: :ok
  def set_value(pid, di, value) do
    di_int = DataId.to_integer(di)
    GenServer.call(pid, {:set_value, di_int, value})
  end

  @doc "Atomically sets multiple `{di, value}` entries in the meter's internal state."
  @spec set_values(server_ref(), Enumerable.t()) :: :ok
  def set_values(pid, entries) when is_map(entries) or is_list(entries) do
    normalized = Map.new(entries, fn {di, value} -> {DataId.to_integer(di), value} end)
    GenServer.call(pid, {:set_values, normalized})
  end

  @doc "Retrieves the value for a given Data Identifier from the meter's internal state."
  @spec get_value(server_ref(), non_neg_integer() | binary() | String.t()) ::
          {:ok, term()} | :error
  def get_value(pid, di) do
    di_int = DataId.to_integer(di)
    GenServer.call(pid, {:get_value, di_int})
  end

  @doc "Updates the meter's communication address."
  @spec set_address(server_ref(), String.t()) :: :ok
  def set_address(pid, new_address) do
    GenServer.call(pid, {:set_address, new_address})
  end

  @doc "Returns the meter's current communication address."
  @spec address(server_ref()) :: String.t()
  def address(pid) do
    GenServer.call(pid, :get_address)
  end

  @doc """
  Returns a sanitized runtime state summary of the TCP server (excluding credentials such as
  `:password` and `:operator_code`).
  """
  @spec state(server_ref()) :: map()
  def state(pid) do
    GenServer.call(pid, :get_state)
  end

  # =========================================================================
  # GenServer Callbacks
  # =========================================================================

  @impl true
  def init(params) do
    common = Slave.normalize_options(params)
    ip = normalize_ip(Keyword.get(params, :ip, Keyword.get(params, :host, {127, 0, 0, 1})))
    port = normalize_port(Keyword.get(params, :port, 0))
    backlog = normalize_positive_int(Keyword.get(params, :backlog, 16), :backlog)
    max_clients = normalize_positive_int(Keyword.get(params, :max_clients, 16), :max_clients)
    idle_timeout_ms = normalize_idle_timeout(Keyword.get(params, :idle_timeout_ms, :infinity))
    rx_framing_timeout = normalize_framing_timeout(Keyword.get(params, :rx_framing_timeout, 500))

    inet_family = if tuple_size(ip) == 8, do: [:inet6], else: []

    listen_opts =
      inet_family ++
        [
          :binary,
          {:packet, :raw},
          {:active, false},
          {:reuseaddr, true},
          {:ip, ip},
          {:backlog, backlog}
        ]

    started = System.monotonic_time()

    case :gen_tcp.listen(port, listen_opts) do
      {:ok, listen_socket} ->
        {:ok, bound_port} = :inet.port(listen_socket)
        server_pid = self()
        acceptor_pid = spawn_link(fn -> accept_loop(listen_socket, server_pid, 50) end)

        state = %__MODULE__{
          address: common.address,
          ip: ip,
          port: bound_port,
          listen_socket: listen_socket,
          acceptor_pid: acceptor_pid,
          status: :open,
          max_clients: max_clients,
          idle_timeout_ms: idle_timeout_ms,
          rx_framing_timeout: rx_framing_timeout,
          clients: %{},
          callback_monitors: %{},
          preamble_count: common.preamble_count,
          max_frame_data_bytes: common.max_frame_data_bytes,
          allow_write_address: common.allow_write_address,
          write_mode: common.write_mode,
          write_callback: common.write_callback,
          password: common.password,
          operator_code: common.operator_code,
          telemetry_context: common.telemetry_context,
          data: common.data
        }

        link_event(link_metadata(state), :listen, :ok, started)
        {:ok, state}

      {:error, reason} ->
        metadata =
          Map.merge(common.telemetry_context, %{
            transport: :tcp,
            role: :slave,
            slave_pid: self(),
            ip: ip,
            port: port
          })

        link_event(metadata, :listen, {:error, reason}, started)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:set_value, di, value}, _from, state) do
    {:reply, :ok, %{state | data: Map.put(state.data, di, value)}}
  end

  def handle_call({:set_values, updates}, _from, state) do
    {:reply, :ok, %{state | data: Map.merge(state.data, updates)}}
  end

  def handle_call({:get_value, di}, _from, state) do
    case Map.fetch(state.data, di) do
      {:ok, val} -> {:reply, {:ok, val}, state}
      :error -> {:reply, :error, state}
    end
  end

  def handle_call({:set_address, new_address}, _from, state) do
    clean_addr = String.pad_leading(new_address, 12, "0")
    {:reply, :ok, %{state | address: clean_addr}}
  end

  def handle_call(:get_address, _from, state) do
    {:reply, state.address, state}
  end

  def handle_call(:get_state, _from, state) do
    summary = %{
      status: state.status,
      address: state.address,
      ip: state.ip,
      port: state.port,
      transport: :tcp,
      client_count: map_size(state.clients),
      max_clients: state.max_clients,
      idle_timeout_ms: state.idle_timeout_ms,
      preamble_count: state.preamble_count,
      write_mode: state.write_mode,
      allow_write_address: state.allow_write_address
    }

    {:reply, summary, state}
  end

  @impl true
  def handle_info({:tcp_accepted, socket}, state) do
    started = System.monotonic_time()

    if map_size(state.clients) >= state.max_clients do
      link_event(link_metadata(state, socket), :client_rejected, {:error, :max_clients}, started)
      :gen_tcp.close(socket)
      {:noreply, state}
    else
      metadata = link_metadata(state, socket)
      {:ok, framer} = Framer.init(telemetry: metadata)

      case :inet.setopts(socket, active: :once) do
        :ok ->
          timer_ref = schedule_idle_timeout(socket, state.idle_timeout_ms)

          clients =
            Map.put(state.clients, socket, %{
              framer: framer,
              timer_ref: timer_ref,
              framing_timer: nil
            })

          link_event(metadata, :client_connected, :ok, started)
          {:noreply, %{state | clients: clients}}

        {:error, reason} ->
          link_event(metadata, :client_connected, {:error, reason}, started)
          :gen_tcp.close(socket)
          {:noreply, state}
      end
    end
  end

  def handle_info({:tcp, socket, data}, state) when is_binary(data) do
    case Map.fetch(state.clients, socket) do
      :error ->
        {:noreply, state}

      {:ok, client} ->
        cancel_timer(client.timer_ref)
        cancel_timer(client.framing_timer)
        {_status, frames, new_framer} = Framer.remove_framing(data, client.framer)
        next_state = process_frames(frames, socket, state)

        case :inet.setopts(socket, active: :once) do
          :ok ->
            timer_ref = schedule_idle_timeout(socket, next_state.idle_timeout_ms)

            framing_timer =
              maybe_schedule_framing_timer(socket, next_state.rx_framing_timeout, new_framer)

            updated_client = %{
              client
              | framer: new_framer,
                timer_ref: timer_ref,
                framing_timer: framing_timer
            }

            {:noreply,
             %{next_state | clients: Map.put(next_state.clients, socket, updated_client)}}

          {:error, reason} ->
            {:noreply, drop_client(next_state, socket, :io_error, {:error, reason})}
        end
    end
  end

  def handle_info({:client_framing_timeout, socket}, state) do
    case Map.fetch(state.clients, socket) do
      {:ok, client} ->
        {:ok, terms, new_framer} = Framer.frame_timeout(client.framer)
        frames = Enum.filter(terms, &is_binary/1)
        next_state = process_frames(frames, socket, state)

        updated_clients =
          case Map.fetch(next_state.clients, socket) do
            {:ok, current} ->
              Map.put(next_state.clients, socket, %{
                current
                | framer: new_framer,
                  framing_timer: nil
              })

            :error ->
              next_state.clients
          end

        {:noreply, %{next_state | clients: updated_clients}}

      :error ->
        {:noreply, state}
    end
  end

  def handle_info({:tcp_closed, socket}, state) do
    {:noreply, drop_client(state, socket, :client_closed, :ok)}
  end

  def handle_info({:tcp_error, socket, reason}, state) do
    {:noreply, drop_client(state, socket, :io_error, {:error, reason})}
  end

  def handle_info({:client_idle_timeout, socket}, state) do
    {:noreply, drop_client(state, socket, :idle_timeout, {:error, :idle_timeout})}
  end

  def handle_info({:write_callback_done, pid, socket, frame, req, started, cb_result}, state) do
    {ref, remaining_monitors} = Map.pop(state.callback_monitors, pid)
    if is_reference(ref), do: Process.demonitor(ref, [:flush])
    state = %{state | callback_monitors: remaining_monitors}
    {next, outcome, error_code, response} = Slave.finish_write_callback(state, req, cb_result)
    next = send_and_report(next, socket, frame, outcome, error_code, response, started)
    {:noreply, next}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, state) do
    case Map.get(state.callback_monitors, pid) do
      ^ref ->
        {:noreply, %{state | callback_monitors: Map.delete(state.callback_monitors, pid)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    started = System.monotonic_time()

    Enum.each(state.callback_monitors, fn {pid, ref} ->
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end)

    Enum.each(state.clients, fn {socket, client} ->
      cancel_timer(client.timer_ref)
      cancel_timer(client.framing_timer)
      :gen_tcp.close(socket)
    end)

    if state.listen_socket do
      :gen_tcp.close(state.listen_socket)
    end

    link_event(link_metadata(state), :shutdown, :ok, started)
    :ok
  end

  # =========================================================================
  # Internal Helpers
  # =========================================================================

  defp accept_loop(listen_socket, server_pid, backoff_ms) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client_socket} ->
        case :gen_tcp.controlling_process(client_socket, server_pid) do
          :ok ->
            send(server_pid, {:tcp_accepted, client_socket})

          {:error, _reason} ->
            :gen_tcp.close(client_socket)
        end

        accept_loop(listen_socket, server_pid, 50)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        Process.sleep(backoff_ms)
        accept_loop(listen_socket, server_pid, min(backoff_ms * 2, 500))
    end
  end

  defp process_frames([], _socket, state), do: state

  defp process_frames([raw_bytes | rest], socket, state) when is_binary(raw_bytes) do
    metadata = link_metadata(state, socket)
    Telemetry.raw_frame(:rx, :tcp, raw_bytes, metadata)

    next_state =
      case Codec.parse_frame(raw_bytes, metadata) do
        {:ok, %Frame{} = frame} ->
          handle_incoming_frame(frame, socket, state)

        _ ->
          state
      end

    process_frames(rest, socket, next_state)
  end

  defp process_frames([_other | rest], socket, state) do
    process_frames(rest, socket, state)
  end

  defp handle_incoming_frame(%Frame{dir: :slave_to_master}, _socket, state), do: state

  defp handle_incoming_frame(%Frame{} = frame, socket, state) do
    if Slave.accepts_frame?(state.address, frame) do
      started = System.monotonic_time()

      case Slave.prepare_async_write_callback(frame, state) do
        {:async, cb, req} ->
          server_pid = self()

          {worker_pid, monitor_ref} =
            spawn_monitor(fn ->
              cb_result =
                try do
                  cb.(req)
                rescue
                  _ -> :callback_exception
                catch
                  _, _ -> :callback_exception
                end

              send(
                server_pid,
                {:write_callback_done, self(), socket, frame, req, started, cb_result}
              )
            end)

          %{state | callback_monitors: Map.put(state.callback_monitors, worker_pid, monitor_ref)}

        {:sync, {next, outcome, error_code, response}} ->
          send_and_report(next, socket, frame, outcome, error_code, response, started)

        :not_async ->
          {next, outcome, error_code, response} = Slave.process_request(frame, state)
          send_and_report(next, socket, frame, outcome, error_code, response, started)
      end
    else
      state
    end
  end

  defp send_and_report(next, socket, frame, outcome, error_code, response, started) do
    write_result =
      if response && Map.has_key?(next.clients, socket) do
        :gen_tcp.send(socket, response)
      else
        nil
      end

    {write_status, write_reason} =
      case write_result do
        nil ->
          {:not_required, nil}

        :ok ->
          Telemetry.raw_frame(:tx, :tcp, response, link_metadata(next, socket))
          {:ok, nil}

        {:error, reason} ->
          {:error, reason}
      end

    Telemetry.emit(
      [:slave, :service],
      %{count: 1, duration: System.monotonic_time() - started},
      Map.merge(link_metadata(next, socket), %{
        address: next.address,
        func: frame.func,
        di: Slave.request_di(frame),
        result: outcome,
        meter_error_code: error_code,
        write_result: write_status,
        reason: write_reason,
        responded: write_status == :ok
      })
    )

    next
  end

  defp drop_client(state, socket, trigger, result) do
    case Map.pop(state.clients, socket) do
      {nil, _clients} ->
        state

      {client, remaining_clients} ->
        started = System.monotonic_time()
        cancel_timer(client.timer_ref)
        cancel_timer(client.framing_timer)
        :gen_tcp.close(socket)
        link_event(link_metadata(state, socket), trigger, result, started)
        %{state | clients: remaining_clients}
    end
  end

  defp maybe_schedule_framing_timer(socket, timeout, %{buffer: buffer})
       when is_integer(timeout) and timeout > 0 and is_binary(buffer) and byte_size(buffer) > 0 do
    Process.send_after(self(), {:client_framing_timeout, socket}, timeout)
  end

  defp maybe_schedule_framing_timer(_socket, _timeout, _framer), do: nil

  defp schedule_idle_timeout(_socket, :infinity), do: nil

  defp schedule_idle_timeout(socket, timeout_ms) when is_integer(timeout_ms) do
    Process.send_after(self(), {:client_idle_timeout, socket}, timeout_ms)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)

  defp link_metadata(state, socket \\ nil) do
    base = %{
      transport: :tcp,
      role: :slave,
      slave_pid: self(),
      ip: state.ip,
      port: state.port
    }

    base = if socket, do: Map.put(base, :client_socket, socket), else: base
    Map.merge(state.telemetry_context, base)
  end

  defp link_event(metadata, trigger, result, started) do
    {status, reason} =
      case result do
        :ok -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end

    Telemetry.emit(
      [:link, :lifecycle],
      %{count: 1, duration: System.monotonic_time() - started},
      Map.merge(metadata, %{trigger: trigger, result: status, reason: reason})
    )
  end

  defp normalize_ip({a, b, c, d} = ip)
       when a in 0..255 and b in 0..255 and c in 0..255 and d in 0..255,
       do: ip

  defp normalize_ip({a, b, c, d, e, f, g, h} = ip)
       when a in 0..0xFFFF and b in 0..0xFFFF and c in 0..0xFFFF and d in 0..0xFFFF and
              e in 0..0xFFFF and f in 0..0xFFFF and g in 0..0xFFFF and h in 0..0xFFFF,
       do: ip

  defp normalize_ip("localhost"), do: {127, 0, 0, 1}

  defp normalize_ip(host) when is_binary(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> ip
      {:error, _} -> raise ArgumentError, "invalid IP address: #{inspect(host)}"
    end
  end

  defp normalize_ip(other) do
    raise ArgumentError,
          "expected :ip/:host to be an IP tuple or string, got: #{inspect(other)}"
  end

  defp normalize_framing_timeout(:infinity), do: 0
  defp normalize_framing_timeout(0), do: 0
  defp normalize_framing_timeout(ms) when is_integer(ms) and ms > 0, do: ms

  defp normalize_framing_timeout(other) do
    raise ArgumentError,
          "expected :rx_framing_timeout to be a non-negative integer or :infinity, got: #{inspect(other)}"
  end

  defp normalize_port(port) when is_integer(port) and port in 0..65_535, do: port

  defp normalize_port(other) do
    raise ArgumentError, "expected :port to be an integer in 0..65535, got: #{inspect(other)}"
  end

  defp normalize_positive_int(val, _key) when is_integer(val) and val > 0, do: val

  defp normalize_positive_int(other, key) do
    raise ArgumentError,
          "expected #{inspect(key)} to be a positive integer, got: #{inspect(other)}"
  end

  defp normalize_idle_timeout(:infinity), do: :infinity
  defp normalize_idle_timeout(ms) when is_integer(ms) and ms > 0, do: ms

  defp normalize_idle_timeout(other) do
    raise ArgumentError,
          "expected :idle_timeout_ms to be a positive integer or :infinity, got: #{inspect(other)}"
  end
end
