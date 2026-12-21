defmodule ExDlt645.Master do
  @moduledoc """
  DL/T 645-2007 Master collector GenServer.

  Issues commands to one or more electricity meters over physical serial ports
  (`Circuits.UART`), in-memory virtual buses (`ExDlt645.VirtualBus`), or TCP sockets.

  Serializes requests to ensure half-duplex RS-485 bus safety with `:busy` protection.
  Supports both synchronous (passive) and asynchronous event-driven (active) modes.
  """

  use GenServer
  import Bitwise

  alias ExDlt645.{BCD, Codec, DataId, Framer, Frame, Telemetry, Transport}

  defstruct parent_pid: nil,
            tty: nil,
            active: false,
            uart_pid: nil,
            transport: Transport.UART,
            timeout: 5_000,
            uart_opts: [],
            status: :closed,
            master_id: nil,
            transport_session: nil,
            frame_summary: false,
            frame_metadata: nil,
            cmd: nil,
            last_cmd: nil

  @type master_ref :: pid() | atom()

  # =========================================================================
  # Client API
  # =========================================================================

  @doc """
  Starts the Master GenServer process.

  ## Parameters
  - `:tty` - Serial device path (e.g. `"/dev/ttyUSB0"`), virtual target (`"virtual"`), or TCP spec (`"tcp://192.168.1.100:10001"`).
  - `:frame_summary` - Emit TX and RX byte counts for diagnostics (default `false`).
  - `:master_id` - Logical link identifier used in telemetry (defaults to the master PID).
  - `:active` - If `true`, asynchronous notifications are delivered to caller PID (default `false`).
  - `:timeout` - Request timeout in milliseconds (default 5,000 ms).
  - `:transport` - Optional explicit Transport module (defaults to resolving based on `:tty`).
  - `:uart_opts` - Options passed to UART or virtual transport (e.g. `[speed: 2400, parity: :even]`).
  """
  @spec start_link(keyword(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(params, gen_opts \\ []) do
    GenServer.start_link(__MODULE__, {params, self()}, gen_opts)
  end

  @doc "Stops the Master GenServer process."
  @spec stop(master_ref()) :: :ok
  def stop(pid), do: GenServer.stop(pid)

  @doc "Returns the current internal state struct of the Master."
  @spec state(master_ref()) :: %__MODULE__{}
  def state(pid), do: GenServer.call(pid, :state)

  @doc "Opens the transport port for the configured device."
  @spec open(master_ref()) :: :ok | {:error, term()}
  def open(pid), do: GenServer.call(pid, :open)

  @doc "Closes the transport port."
  @spec close(master_ref()) :: :ok
  def close(pid), do: GenServer.call(pid, :close)

  @doc """
  Reads a data item identified by `di` from meter `address`.
  Returns `{:ok, parsed_value}` or `{:ok, %Frame{}}` if `raw: true`.
  """
  @spec read_data(master_ref(), String.t(), non_neg_integer() | binary() | String.t(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def read_data(pid, address, di, opts \\ []) do
    packet = Codec.pack_read_request(address, di, opts)
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: address,
      di: di,
      func: 0x11,
      match_read: true,
      telemetry_context: request_telemetry_context(opts)
    }

    case dispatch(pid, :request, meta, packet, timeout) do
      {:ok, %Frame{} = frame} ->
        if Keyword.get(opts, :raw, false) do
          {:ok, frame}
        else
          scaled = apply_scaling(frame.data_parsed, di, opts)
          {:ok, scaled}
        end

      other ->
        other
    end
  end

  @doc """
  Reads meter address using broadcast frame (0x13).
  Typically only one meter should be attached to the bus when invoking this.
  """
  @spec read_address(master_ref(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def read_address(pid, opts \\ []) do
    packet = Codec.pack_read_address_request(opts)
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: "AAAAAAAAAAAA",
      di: nil,
      func: 0x13,
      telemetry_context: request_telemetry_context(opts)
    }

    case dispatch(pid, :request, meta, packet, timeout) do
      {:ok, %Frame{} = frame} ->
        {:ok, frame.data_parsed}

      other ->
        other
    end
  end

  @doc """
  Writes data to meter `address`.
  """
  @spec write_data(master_ref(), String.t(), non_neg_integer() | binary(), binary(), keyword()) ::
          :ok | {:ok, Frame.t()} | {:error, term()}
  def write_data(pid, address, di, data_payload, opts \\ []) do
    pwd = Keyword.get(opts, :password, <<0, 0, 0, 0>>)
    op = Keyword.get(opts, :operator_code, <<0, 0, 0, 0>>)
    packet = Codec.pack_write_request(address, di, data_payload, pwd, op, opts)
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: address,
      di: di,
      func: 0x14,
      telemetry_context: request_telemetry_context(opts)
    }

    case dispatch(pid, :request, meta, packet, timeout) do
      {:ok, %Frame{} = frame} ->
        if Keyword.get(opts, :raw, false), do: {:ok, frame}, else: :ok

      other ->
        other
    end
  end

  @doc """
  Writes a new address to meter `old_address`.
  """
  @spec write_address(master_ref(), String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def write_address(pid, old_address, new_address, opts \\ []) do
    packet = Codec.pack_write_address_request(old_address, new_address, opts)
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: old_address,
      new_address: new_address,
      di: nil,
      func: 0x15,
      telemetry_context: request_telemetry_context(opts)
    }

    case dispatch(pid, :request, meta, packet, timeout) do
      {:ok, %Frame{}} -> :ok
      other -> other
    end
  end

  @doc """
  Broadcasts time synchronization frame (0x08).
  """
  @spec sync_time(master_ref(), NaiveDateTime.t() | DateTime.t(), keyword()) ::
          :ok | {:error, term()}
  def sync_time(pid, datetime, opts \\ []) do
    packet = Codec.pack_sync_time_request(datetime, opts)
    timeout = Keyword.get(opts, :timeout, 1_000)

    meta = %{
      address: "999999999999",
      di: nil,
      func: 0x08,
      telemetry_context: request_telemetry_context(opts)
    }

    # Broadcast commands usually don't have slave reply on RS-485
    dispatch(pid, :broadcast, meta, packet, timeout)
  end

  @doc """
  Sends a freeze command (0x16) to meter `address`.
  """
  @spec freeze(master_ref(), String.t(), binary(), keyword()) :: :ok | {:error, term()}
  def freeze(pid, address, freeze_time_bytes, opts \\ []) do
    packet = Codec.pack_freeze_request(address, freeze_time_bytes, opts)
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: address,
      di: nil,
      func: 0x16,
      telemetry_context: request_telemetry_context(opts)
    }

    case dispatch(pid, :request, meta, packet, timeout) do
      {:ok, %Frame{}} -> :ok
      other -> other
    end
  end

  @doc """
  Sends a raw DL/T 645 packet.
  """
  @spec custom_request(master_ref(), binary(), keyword()) :: {:ok, Frame.t()} | {:error, term()}
  def custom_request(pid, raw_packet, opts \\ []) do
    timeout = Keyword.get(opts, :timeout)

    meta = %{
      address: "custom",
      di: nil,
      func: nil,
      telemetry_context: request_telemetry_context(opts)
    }

    dispatch(pid, :request, meta, raw_packet, timeout)
  end

  defp request_telemetry_context(opts) do
    opts
    |> Keyword.get(:telemetry_context, %{})
    |> Telemetry.normalize_context()
  end

  # =========================================================================
  # GenServer Callbacks
  # =========================================================================

  @impl true
  def init({params, parent_pid}) do
    active = Keyword.get(params, :active, false)
    tty = Keyword.fetch!(params, :tty)
    timeout = Keyword.get(params, :timeout, 5_000)
    uart_opts = Keyword.get(params, :uart_opts, speed: 2400)
    parent_pid = if active, do: parent_pid

    transport = Transport.resolve_transport(params, tty)
    {:ok, uart_pid} = transport.start_link()
    master_id = Keyword.get(params, :master_id, self())

    frame_metadata =
      Map.merge(Telemetry.normalize_context(Keyword.get(params, :telemetry_context)), %{
        transport: Telemetry.transport_type(transport),
        role: :master,
        master_id: master_id
      })

    state = %__MODULE__{
      parent_pid: parent_pid,
      tty: tty,
      active: active,
      uart_pid: uart_pid,
      transport: transport,
      timeout: timeout,
      uart_opts: uart_opts,
      master_id: master_id,
      frame_summary: Keyword.get(params, :frame_summary, false),
      frame_metadata: frame_metadata
    }

    {:ok, open_uart(state, :initial_open)}
  end

  @impl true
  def handle_call(:state, _from, state), do: {:reply, state, state}

  def handle_call(:open, _from, state) do
    {:reply, :ok, state |> interrupt(:reopen) |> open_uart(:reopen)}
  end

  def handle_call(:close, _from, state) do
    state = interrupt(state, :local_close)
    close_uart(state, :local_close)
    {:reply, :ok, %{state | status: :closed, last_cmd: nil}}
  end

  def handle_call({operation, meta, packet, custom_timeout, enqueued}, _from, state)
      when operation in [:request, :broadcast] do
    received_at = System.monotonic_time()
    timeout = custom_timeout || state.timeout
    {context, meta} = Map.pop(meta, :telemetry_context, %{})
    request_context = Telemetry.normalize_context(context)

    native_metadata =
      Telemetry.request_metadata(
        transport_type(state),
        :master,
        mode(state),
        meta.address,
        meta.func,
        meta.di
      )
      |> Map.merge(%{
        command: if(meta.func, do: Codec.func_name(meta.func), else: :custom),
        operation: operation,
        request_id: make_ref(),
        master_id: state.master_id,
        master_pid: self(),
        transport_pid: state.uart_pid,
        normalized_di: if(meta.di != nil, do: DataId.to_integer(meta.di)),
        timeout_ms: timeout
      })

    metadata =
      state.frame_metadata
      |> Map.merge(request_context)
      |> Map.merge(native_metadata)

    started = Telemetry.start(metadata)

    request = %{
      meta: meta,
      metadata: metadata,
      started: started,
      measurements: %{queue_duration: max(received_at - enqueued, 0)}
    }

    case state do
      %{status: :closed} -> finish_call(state, request, {:error, :closed}, :admission)
      %{cmd: cmd} when cmd != nil -> finish_call(state, request, {:error, :busy}, :admission)
      _ -> send_request(state, request, packet, timeout, operation)
    end
  end

  @impl true
  def handle_info(
        {:async_done, id, outcome, finished_at},
        %{cmd: %{metadata: %{request_id: id}} = cmd} = state
      ) do
    Process.demonitor(cmd.monitor, [:flush])
    result = finish_read(cmd, outcome, finished_at)
    notify(state.parent_pid, cmd.meta, result)
    {:noreply, %{state | cmd: nil, last_cmd: cmd.meta}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{cmd: %{monitor: ref} = cmd} = state) do
    result = {:error, {:task_interrupted, exit_reason(reason)}}
    finish(cmd, result, :interrupted)
    notify(state.parent_pid, cmd.meta, result)
    {:noreply, %{state | cmd: nil, last_cmd: cmd.meta}}
  end

  def handle_info({:ex_dlt645_transport, pid, session, trigger, reason}, %{uart_pid: pid} = state) do
    link_event(state, trigger, {:error, reason}, System.monotonic_time())
    state = if session == state.transport_session, do: %{state | status: :closed}, else: state
    {:noreply, state}
  end

  def handle_info({:circuits_uart, _tty, {:error, reason}}, state) do
    link_event(state, :io_error, {:error, reason}, System.monotonic_time())
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    interrupt(state, :shutdown)

    if state.uart_pid && Process.alive?(state.uart_pid) do
      close_uart(state, :shutdown)
      state.transport.stop(state.uart_pid)
    end

    :ok
  end

  defp dispatch(pid, operation, meta, packet, timeout) do
    GenServer.call(pid, {operation, meta, packet, timeout, System.monotonic_time()}, :infinity)
  end

  defp send_request(state, request, packet, timeout, operation) do
    with {:ok, request} <-
           send_stage(request, :flush, fn -> state.transport.flush(state.uart_pid) end),
         {:ok, request} <-
           send_stage(request, :write, fn -> state.transport.write(state.uart_pid, packet) end) do
      request = put_in(request.measurements[:tx_bytes], byte_size(packet))
      Telemetry.raw_frame(:tx, transport_type(state), packet, request.metadata)
      summarize(state, request, :tx, packet)

      case operation do
        :broadcast -> finish_call(state, request, :ok, :write)
        :request -> await_reply(state, request, timeout)
      end
    else
      {:error, request, reason, stage} ->
        if state.transport != Transport.Tcp or reason != :closed,
          do: link_event(state, :io_error, {:error, reason}, System.monotonic_time(), stage)

        finish_call(state, request, {:error, reason}, stage)
    end
  end

  defp send_stage(request, stage, operation) do
    started = System.monotonic_time()
    result = transport_operation(operation)
    measurement = if stage == :flush, do: :flush_duration, else: :write_duration
    request = put_in(request.measurements[measurement], System.monotonic_time() - started)

    case result do
      :ok -> {:ok, request}
      {:error, reason} -> {:error, request, reason, stage}
    end
  end

  defp await_reply(state, request, timeout) do
    request = Map.put(request, :wait_started, System.monotonic_time())

    if state.active do
      master = self()

      {worker, monitor} =
        spawn_monitor(fn ->
          outcome = read_reply(state, request, timeout)

          send(
            master,
            {:async_done, request.metadata.request_id, outcome, System.monotonic_time()}
          )
        end)

      {:reply, :ok, %{state | cmd: Map.merge(request, %{worker: worker, monitor: monitor})}}
    else
      outcome = read_reply(state, request, timeout)
      result = finish_read(request, outcome, System.monotonic_time())
      {:reply, result, %{state | last_cmd: request.meta}}
    end
  end

  defp interrupt(%{cmd: nil} = state, _trigger), do: state

  defp interrupt(%{cmd: cmd} = state, trigger) do
    Process.exit(cmd.worker, :kill)
    Process.demonitor(cmd.monitor, [:flush])
    result = {:error, {:task_interrupted, trigger}}
    finish(cmd, result, :interrupted)
    notify(state.parent_pid, cmd.meta, result)
    %{state | cmd: nil}
  end

  defp transport_operation(operation) do
    operation.()
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, exit_reason(reason)}
  end

  defp exit_reason(reason) when is_atom(reason), do: reason
  defp exit_reason(_reason), do: :exception

  defp finish_call(state, request, result, stage) do
    finish(request, result, stage)
    {:reply, result, state}
  end

  defp finish(request, result, stage) do
    classification =
      case {request.metadata.operation, result, stage} do
        {:broadcast, :ok, _} -> :broadcast_written
        {_, {:ok, _}, _} -> :reply_received
        {_, _, :admission} -> :rejected
        _ -> :failed
      end

    metadata = Map.merge(request.metadata, %{stage: stage, outcome: classification})
    Telemetry.stop(metadata, request.started, result, request.measurements)
  end

  defp finish_read(request, {result, stage, rx_bytes, skipped}, finished_at) do
    measurements =
      Map.merge(request.measurements, %{
        rx_bytes: rx_bytes,
        reply_wait_duration: finished_at - request.wait_started
      })

    Telemetry.emit([:request, :matching], Map.put(skipped, :rx_bytes, rx_bytes), request.metadata)

    if stage == :transport_read and request.metadata.transport != :tcp do
      {:error, reason} = result

      Telemetry.emit(
        [:link, :lifecycle],
        %{count: 1},
        request.metadata
        |> Map.take([:transport, :role, :master_id, :master_pid, :transport_pid])
        |> Map.merge(%{trigger: :io_error, stage: :read, result: :error, reason: reason})
      )
    end

    finish(%{request | measurements: measurements}, result, stage)
    result
  end

  defp open_uart(state, trigger) do
    started = System.monotonic_time()

    session = make_ref()

    opts =
      state.uart_opts
      |> Keyword.put_new(:speed, 2400)
      |> Keyword.put_new(:active, false)
      |> Keyword.update(:framing, default_framing(state), fn
        Framer ->
          {Framer, telemetry: state.frame_metadata}

        {Framer, args} when is_list(args) ->
          {Framer, Keyword.put_new(args, :telemetry, state.frame_metadata)}

        framing ->
          framing
      end)

    opts =
      if state.transport == Transport.Tcp,
        do: Keyword.put(opts, :transport_session, session),
        else: opts

    result = transport_operation(fn -> state.transport.open(state.uart_pid, state.tty, opts) end)
    link_event(state, trigger, result, started)
    %{state | status: if(result == :ok, do: :open, else: :closed), transport_session: session}
  end

  defp default_framing(%{transport: Transport.UART} = state) do
    if state.uart_opts[:rx_framing_timeout] do
      {Framer, telemetry: state.frame_metadata}
    else
      Circuits.UART.Framing.None
    end
  end

  defp default_framing(state), do: {Framer, telemetry: state.frame_metadata}

  defp uart_framing?(%{transport: Transport.UART} = state) do
    case Keyword.get_lazy(state.uart_opts, :framing, fn -> default_framing(state) end) do
      Framer -> true
      {Framer, _args} -> true
      _ -> false
    end
  end

  defp uart_framing?(_state), do: false

  defp close_uart(state, trigger) do
    started = System.monotonic_time()
    result = transport_operation(fn -> state.transport.close(state.uart_pid) end)
    link_event(state, trigger, result, started)
  end

  defp link_event(state, trigger, result, started, stage \\ nil) do
    {status, reason} =
      case result do
        :ok -> {:ok, nil}
        {:error, reason} -> {:error, reason}
      end

    Telemetry.emit(
      [:link, :lifecycle],
      %{count: 1, duration: System.monotonic_time() - started},
      Map.merge(state.frame_metadata, %{
        master_pid: self(),
        transport_pid: state.uart_pid,
        trigger: trigger,
        stage: stage,
        result: status,
        reason: reason
      })
    )
  end

  defp read_reply(state, request, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    # A configured UART DL/T 645 framer already reports its own discards.
    metadata = if not uart_framing?(state), do: request.metadata
    framer = %Framer{telemetry: metadata}
    skipped = %{direction: 0, address: 0, function: 0, di: 0, decode_error: 0}
    read_loop(state, framer, deadline, request, 0, skipped)
  end

  defp read_loop(state, framer, deadline, request, rx_bytes, skipped) do
    remaining = deadline - System.monotonic_time(:millisecond)

    read =
      if remaining > 0,
        do: transport_operation(fn -> state.transport.read(state.uart_pid, remaining) end),
        else: {:ok, <<>>}

    case read do
      {:ok, <<>>} ->
        {:ok, terms, _next_framer} = Framer.frame_timeout(framer)
        frames = Enum.filter(terms, &is_binary/1)

        if frames != [] and Telemetry.raw_frame_enabled?() do
          Enum.each(
            frames,
            &Telemetry.raw_frame(:rx, transport_type(state), &1, request.metadata)
          )
        end

        case find_reply(frames, request, skipped) do
          {nil, counts} ->
            stage = if counts.decode_error > 0, do: :decode, else: :wait_timeout
            {{:error, :timeout}, stage, rx_bytes, counts}

          {%Frame{is_error: true, error_code: code}, counts} ->
            {{:error, {:meter_error, code, Codec.error_reason(code)}}, :meter, rx_bytes, counts}

          {frame, counts} ->
            {{:ok, frame}, :reply, rx_bytes, counts}
        end

      {:ok, {:partial, chunk}} when state.transport == Transport.UART ->
        # The UART framer has timed out and already reported these bytes.
        read_loop(state, framer, deadline, request, rx_bytes + byte_size(chunk), skipped)

      {:ok, chunk} when is_binary(chunk) ->
        read_chunk(chunk, state, framer, deadline, request, rx_bytes, skipped)

      {:ok, {:partial, chunk}} ->
        read_chunk(chunk, state, framer, deadline, request, rx_bytes, skipped)

      {:ok, {:error, reason, _data}} ->
        {{:error, reason}, :transport_read, rx_bytes, skipped}

      {:error, reason} ->
        {{:error, reason}, :transport_read, rx_bytes, skipped}
    end
  end

  defp read_chunk(chunk, state, framer, deadline, request, rx_bytes, skipped) do
    summarize(state, request, :rx, chunk)
    {_, frames, next_framer} = Framer.remove_framing(chunk, framer)

    if Telemetry.raw_frame_enabled?() do
      Enum.each(frames, &Telemetry.raw_frame(:rx, transport_type(state), &1, request.metadata))
    end

    rx_bytes = rx_bytes + byte_size(chunk)

    case find_reply(frames, request, skipped) do
      {nil, counts} ->
        read_loop(state, next_framer, deadline, request, rx_bytes, counts)

      {%Frame{is_error: true, error_code: code}, counts} ->
        {{:error, {:meter_error, code, Codec.error_reason(code)}}, :meter, rx_bytes, counts}

      {frame, counts} ->
        {{:ok, frame}, :reply, rx_bytes, counts}
    end
  end

  defp summarize(%{frame_summary: true}, request, direction, bytes) do
    Telemetry.emit(
      [:wire, :summary],
      %{bytes: byte_size(bytes), count: 1},
      Map.put(request.metadata, :direction, direction)
    )
  end

  defp summarize(_state, _request, _direction, _bytes), do: :ok

  defp find_reply(frames, request, skipped) do
    Enum.reduce_while(frames, {nil, skipped}, fn bytes, {nil, counts} ->
      case Codec.parse_frame(bytes, request.metadata) do
        {:ok, frame} ->
          case mismatch(frame, request.meta) do
            nil -> {:halt, {frame, counts}}
            reason -> {:cont, {nil, Map.update!(counts, reason, &(&1 + 1))}}
          end

        {:error, _} ->
          {:cont, {nil, Map.update!(counts, :decode_error, &(&1 + 1))}}
      end
    end)
  end

  defp mismatch(_frame, %{func: nil}), do: nil

  defp mismatch(frame, %{func: 0x13}) do
    cond do
      frame.dir != :slave_to_master -> :direction
      frame.func != 0x13 -> :function
      not valid_slave_address?(frame.address) -> :address
      true -> nil
    end
  end

  defp mismatch(frame, %{func: func, address: address} = meta) when is_integer(func) do
    cond do
      frame.dir != :slave_to_master ->
        :direction

      not address_matches?(frame.address, address, meta) ->
        :address

      frame.func != func ->
        :function

      func == 0x11 and Map.get(meta, :match_read, false) and not frame.is_error and
          frame.di != DataId.to_integer(meta.di) ->
        :di

      true ->
        nil
    end
  end

  defp mismatch(_frame, _meta), do: nil

  defp address_matches?(frame_addr, expected_addr, %{func: 0x15, new_address: new_addr})
       when is_binary(new_addr) do
    BCD.address_match?(frame_addr, String.trim(expected_addr)) or
      BCD.address_match?(frame_addr, String.trim(new_addr))
  end

  defp address_matches?(frame_addr, expected_addr, _meta) do
    BCD.address_match?(frame_addr, String.trim(expected_addr))
  end

  defp valid_slave_address?(addr) when is_binary(addr), do: byte_size(String.trim(addr)) > 0
  defp valid_slave_address?(_), do: false

  defp apply_scaling(val, di, opts) when is_float(val) do
    scaled =
      cond do
        multiplier = opts[:multiplier] ->
          val * multiplier

        (ct = opts[:ct]) && is_current_di?(di) ->
          val * ct

        (pt = opts[:pt]) && is_voltage_di?(di) ->
          val * pt

        opts[:ct] || opts[:pt] ->
          ratio = (opts[:ct] || 1) * (opts[:pt] || 1)
          val * ratio

        true ->
          val
      end

    Float.round(scaled, 4)
  end

  defp apply_scaling(val, di, opts) when is_integer(val) do
    cond do
      multiplier = opts[:multiplier] ->
        val * multiplier

      (ct = opts[:ct]) && is_current_di?(di) ->
        val * ct

      (pt = opts[:pt]) && is_voltage_di?(di) ->
        val * pt

      opts[:ct] || opts[:pt] ->
        ratio = (opts[:ct] || 1) * (opts[:pt] || 1)
        val * ratio

      true ->
        val
    end
  end

  defp apply_scaling(val, _di, _opts), do: val

  defp is_current_di?(di) do
    di_int = DataId.to_integer(di)
    di_int >>> 16 == 0x0202
  end

  defp is_voltage_di?(di) do
    di_int = DataId.to_integer(di)
    di_int >>> 16 == 0x0201
  end

  defp notify(nil, _meta, _result), do: :ok

  defp notify(parent_pid, meta, result) do
    send(parent_pid, {:ex_dlt645, meta, result})
  end

  defp mode(%__MODULE__{active: true}), do: :active
  defp mode(%__MODULE__{active: false}), do: :passive

  defp transport_type(state), do: Telemetry.transport_type(state.transport)
end
