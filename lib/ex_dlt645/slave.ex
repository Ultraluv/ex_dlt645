defmodule ExDlt645.Slave do
  @moduledoc """
  DL/T 645-2007 Slave (Electricity Meter Simulator) GenServer.

  Simulates an actual electricity meter responding to DL/T 645 master requests
  over physical serial ports, in-memory virtual buses, or TCP sockets.

  Maintains internal registers/state for energy, voltage, current, power, parameters,
  and responds automatically to standard DL/T 645 function codes.
  """

  use GenServer

  import Bitwise

  alias ExDlt645.{BCD, Codec, DataId, Framer, Frame, Telemetry, Transport}

  defstruct address: "000000000001",
            tty: "virtual",
            uart_pid: nil,
            transport: Transport.Virtual,
            uart_opts: [],
            status: :closed,
            preamble_count: 4,
            max_frame_data_bytes: 196,
            allow_write_address: true,
            write_mode: :memory,
            write_callback: nil,
            password: nil,
            operator_code: nil,
            telemetry_context: %{},
            callback_monitors: %{},
            data: %{},
            framer: %Framer{}

  @type slave_ref :: pid() | atom()
  @type write_mode :: :memory | :read_only | :callback
  @type write_callback :: (map() -> :ok | {:ok, term()} | {:error, byte()})

  # =========================================================================
  # Client API
  # =========================================================================

  @doc """
  Starts a DL/T 645 Slave GenServer.

  ## Parameters
  - `:address` - 12-digit meter address string (e.g. `"123456789012"`).
  - `:tty` - Serial device or virtual bus (e.g. `"virtual"`).
  - `:transport` - Optional explicit Transport module.
  - `:data` - Map of initial data items `%{di => value}`.
  - `:preamble_count` - Number of `0xFE` preamble bytes on response frames (`0..4`, default `4`).
  - `:max_frame_data_bytes` - Maximum payload bytes per `0x11`/`0x12` response frame before auto-chunking (`1..196`, default `196`).
  - `:uart_opts` - Options passed to UART or virtual transport (defaults to `data_bits: 8, parity: :even, stop_bits: 1, rx_framing_timeout: 500`).
  - `:allow_write_address` - Whether `0x15` write-address requests are allowed (default `true`).
    When `false`, `0x15` returns DL/T 645 error code `0x04` (unauthorized) without mutating address.
  - `:write_mode` - Handling mode for `0x14` write-data requests: `:memory` (default), `:read_only`,
    or `:callback`.
  - `:write_callback` - 1-arity callback invoked in `:callback` mode with
    `%{address: String.t(), di: non_neg_integer(), password: binary(), operator_code: binary(), value: term(), raw_value: binary()}`.
    Must return `:ok`, `{:ok, stored_value}`, or `{:error, error_code}`.
  - `:password` - Optional 4-byte binary required for `0x14` write requests when set.
  - `:operator_code` - Optional 4-byte binary required for `0x14` write requests when set.
  - `:telemetry_context` - Optional map/keyword list merged into all slave telemetry events
    without overwriting native library metadata fields.
  """
  @spec start_link(keyword(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(params, gen_opts \\ []) do
    GenServer.start_link(__MODULE__, params, gen_opts)
  end

  @doc "Stops the Slave GenServer process."
  @spec stop(slave_ref()) :: :ok
  def stop(pid), do: GenServer.stop(pid)

  @doc "Sets the value for a given Data Identifier in the meter's internal state."
  @spec set_value(slave_ref(), non_neg_integer() | binary() | String.t(), term()) :: :ok
  def set_value(pid, di, value) do
    di_int = DataId.to_integer(di)
    GenServer.call(pid, {:set_value, di_int, value})
  end

  @doc "Atomically sets multiple `{di, value}` entries in the meter's internal state."
  @spec set_values(slave_ref(), Enumerable.t()) :: :ok
  def set_values(pid, entries) when is_map(entries) or is_list(entries) do
    normalized = Map.new(entries, fn {di, value} -> {DataId.to_integer(di), value} end)
    GenServer.call(pid, {:set_values, normalized})
  end

  @doc "Retrieves the value for a given Data Identifier from the meter's internal state."
  @spec get_value(slave_ref(), non_neg_integer() | binary() | String.t()) ::
          {:ok, term()} | :error
  def get_value(pid, di) do
    di_int = DataId.to_integer(di)
    GenServer.call(pid, {:get_value, di_int})
  end

  @doc "Updates the meter's communication address."
  @spec set_address(slave_ref(), String.t()) :: :ok
  def set_address(pid, new_address) do
    GenServer.call(pid, {:set_address, new_address})
  end

  @doc "Returns the meter's current communication address."
  @spec address(slave_ref()) :: String.t()
  def address(pid) do
    GenServer.call(pid, :get_address)
  end

  @doc """
  Returns a sanitized runtime state summary of the slave (excluding credentials such as
  `:password` and `:operator_code`).
  """
  @spec state(slave_ref()) :: map()
  def state(pid) do
    GenServer.call(pid, :get_state)
  end

  # =========================================================================
  # GenServer Callbacks
  # =========================================================================

  @impl true
  def init(params) do
    common = normalize_options(params)
    tty = Keyword.get(params, :tty, "virtual")
    uart_opts = Keyword.get(params, :uart_opts, speed: 2400)

    transport = Transport.resolve_transport(params, tty)
    {:ok, uart_pid} = transport.start_link()

    metadata = link_metadata(transport, uart_pid, common.telemetry_context)

    opts =
      uart_opts
      |> Keyword.put(:active, true)
      |> Keyword.put_new(:speed, 2400)
      |> Keyword.put_new(:data_bits, 8)
      |> Keyword.put_new(:parity, :even)
      |> Keyword.put_new(:stop_bits, 1)
      |> Keyword.put_new(:rx_framing_timeout, 500)
      |> Keyword.put_new(:framing, {Framer, telemetry: metadata})

    started = System.monotonic_time()
    result = transport.open(uart_pid, tty, opts)
    link_event(metadata, :initial_open, result, started)
    status = if result == :ok, do: :open, else: :closed

    state = %__MODULE__{
      telemetry_context: common.telemetry_context,
      address: common.address,
      tty: tty,
      uart_pid: uart_pid,
      transport: transport,
      uart_opts: uart_opts,
      status: status,
      preamble_count: common.preamble_count,
      max_frame_data_bytes: common.max_frame_data_bytes,
      allow_write_address: common.allow_write_address,
      write_mode: common.write_mode,
      write_callback: common.write_callback,
      password: common.password,
      operator_code: common.operator_code,
      data: common.data
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:set_value, di, value}, _from, state) do
    new_data = Map.put(state.data, di, value)
    {:reply, :ok, %{state | data: new_data}}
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
      tty: state.tty,
      transport: Telemetry.transport_type(state.transport),
      preamble_count: state.preamble_count,
      write_mode: state.write_mode,
      allow_write_address: state.allow_write_address
    }

    {:reply, summary, state}
  end

  # UART Messages from Transport
  @impl true
  def handle_info({:circuits_uart, _tty, {:error, reason}}, state) do
    link_event(
      link_metadata(state.transport, state.uart_pid, state.telemetry_context),
      :io_error,
      {:error, reason},
      System.monotonic_time()
    )

    {:noreply, state}
  end

  def handle_info(
        {:ex_dlt645_transport, pid, _session, trigger, reason},
        %{uart_pid: pid} = state
      ) do
    link_event(
      link_metadata(state.transport, pid, state.telemetry_context),
      trigger,
      {:error, reason},
      System.monotonic_time()
    )

    {:noreply, %{state | status: :closed}}
  end

  def handle_info({:circuits_uart, _tty, raw_bytes}, state) when is_binary(raw_bytes) do
    metadata = link_metadata(state.transport, state.uart_pid, state.telemetry_context)
    Telemetry.raw_frame(:rx, Telemetry.transport_type(state.transport), raw_bytes, metadata)

    # When Framer emits framed packet
    case Codec.parse_frame(raw_bytes, metadata) do
      {:ok, %Frame{} = frame} ->
        handle_incoming_frame(frame, state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:write_callback_done, pid, frame, req, started, cb_result}, state) do
    {ref, remaining_monitors} = Map.pop(state.callback_monitors, pid)
    if is_reference(ref), do: Process.demonitor(ref, [:flush])
    state = %{state | callback_monitors: remaining_monitors}
    {next, outcome, error_code, response} = finish_write_callback(state, req, cb_result)
    next = send_and_report(next, frame, outcome, error_code, response, started)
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
    Enum.each(state.callback_monitors, fn {pid, ref} ->
      Process.demonitor(ref, [:flush])
      Process.exit(pid, :kill)
    end)

    if state.uart_pid do
      started = System.monotonic_time()
      result = state.transport.close(state.uart_pid)

      link_event(
        link_metadata(state.transport, state.uart_pid, state.telemetry_context),
        :shutdown,
        result,
        started
      )

      state.transport.stop(state.uart_pid)
    end

    :ok
  end

  # Frame handling logic
  defp handle_incoming_frame(%Frame{dir: :slave_to_master}, state) do
    # Ignore responses from other slaves
    {:noreply, state}
  end

  defp handle_incoming_frame(%Frame{} = frame, state) do
    if accepts_frame?(state.address, frame) do
      started = System.monotonic_time()

      case prepare_async_write_callback(frame, state) do
        {:async, cb, req} ->
          slave_pid = self()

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

              send(slave_pid, {:write_callback_done, self(), frame, req, started, cb_result})
            end)

          {:noreply,
           %{state | callback_monitors: Map.put(state.callback_monitors, worker_pid, monitor_ref)}}

        {:sync, {next, outcome, error_code, response}} ->
          {:noreply, send_and_report(next, frame, outcome, error_code, response, started)}

        :not_async ->
          {next, outcome, error_code, response} = process_request(frame, state)
          {:noreply, send_and_report(next, frame, outcome, error_code, response, started)}
      end
    else
      # Not addressed to this meter
      {:noreply, state}
    end
  end

  defp send_and_report(next, frame, outcome, error_code, response, started) do
    metadata = link_metadata(next.transport, next.uart_pid, next.telemetry_context)
    write_result = if response, do: next.transport.write(next.uart_pid, response)

    {write_status, write_reason} =
      case write_result do
        nil ->
          {:not_required, nil}

        :ok ->
          Telemetry.raw_frame(:tx, Telemetry.transport_type(next.transport), response, metadata)
          {:ok, nil}

        {:error, reason} ->
          {:error, reason}
      end

    Telemetry.emit(
      [:slave, :service],
      %{count: 1, duration: System.monotonic_time() - started},
      Map.merge(metadata, %{
        address: next.address,
        func: frame.func,
        di: request_di(frame),
        result: outcome,
        meter_error_code: error_code,
        write_result: write_status,
        reason: write_reason,
        responded: write_status == :ok
      })
    )

    next
  end

  @doc false
  def normalize_options(params) do
    address = Keyword.get(params, :address, "000000000001") |> String.pad_leading(12, "0")
    data = Keyword.get(params, :data, default_meter_data())
    normalized_data = Map.new(data, fn {k, v} -> {DataId.to_integer(k), v} end)

    preamble_count = normalize_preamble_count(Keyword.get(params, :preamble_count, 4))

    max_frame_data_bytes =
      normalize_max_frame_data_bytes(Keyword.get(params, :max_frame_data_bytes, 196))

    allow_write_address =
      normalize_bool(Keyword.get(params, :allow_write_address, true), :allow_write_address)

    write_mode = normalize_write_mode(Keyword.get(params, :write_mode, :memory))
    write_callback = Keyword.get(params, :write_callback)
    password = normalize_credential(Keyword.get(params, :password), :password)
    operator_code = normalize_credential(Keyword.get(params, :operator_code), :operator_code)
    telemetry_context = Telemetry.normalize_context(Keyword.get(params, :telemetry_context))

    %{
      address: address,
      data: normalized_data,
      preamble_count: preamble_count,
      max_frame_data_bytes: max_frame_data_bytes,
      allow_write_address: allow_write_address,
      write_mode: write_mode,
      write_callback: write_callback,
      password: password,
      operator_code: operator_code,
      telemetry_context: telemetry_context
    }
  end

  @doc false
  def accepts_frame?(meter_address, %Frame{address: target_address, func: func}) do
    if BCD.broadcast_address?(target_address) do
      func in [0x08, 0x16]
    else
      BCD.address_match?(meter_address, target_address)
    end
  end

  @doc false
  def process_request(%Frame{func: 0x11, di: di}, state) do
    with {:ok, value} <- Map.fetch(state.data, di),
         {:ok, encoded} <- DataId.encode_value(di, value) do
      max_first = state.max_frame_data_bytes

      if byte_size(encoded) <= max_first do
        pack_opts = [preamble_count: state.preamble_count, has_next: false]
        {state, :ok, nil, Codec.pack_read_response(state.address, di, encoded, pack_opts)}
      else
        <<chunk::bytes-size(^max_first), _rest::binary>> = encoded
        pack_opts = [preamble_count: state.preamble_count, has_next: true]
        {state, :ok, nil, Codec.pack_read_response(state.address, di, chunk, pack_opts)}
      end
    else
      :error -> service_error(state, 0x11, 0x02, :unknown_di)
      {:error, _} -> service_error(state, 0x11, 0x01, :invalid_value)
    end
  end

  def process_request(%Frame{func: 0x12, di: di, seq: seq}, state)
      when is_integer(seq) and seq >= 1 do
    with {:ok, value} <- Map.fetch(state.data, di),
         {:ok, encoded} <- DataId.encode_value(di, value) do
      first_len = state.max_frame_data_bytes
      cont_len = min(state.max_frame_data_bytes, 195)
      offset = first_len + (seq - 1) * cont_len
      total = byte_size(encoded)

      if offset < total do
        remaining = total - offset
        take = min(cont_len, remaining)
        chunk = binary_part(encoded, offset, take)
        has_next = offset + take < total
        pack_opts = [preamble_count: state.preamble_count, has_next: has_next]

        {state, :ok, nil,
         Codec.pack_read_after_response(state.address, di, chunk, seq, pack_opts)}
      else
        service_error(state, 0x12, 0x02, :no_requested_data)
      end
    else
      :error -> service_error(state, 0x12, 0x02, :unknown_di)
      {:error, _} -> service_error(state, 0x12, 0x01, :invalid_value)
    end
  end

  def process_request(%Frame{func: 0x12}, state) do
    service_error(state, 0x12, 0x02, :no_requested_data)
  end

  def process_request(%Frame{func: 0x13}, state) do
    pack_opts = [preamble_count: state.preamble_count]
    {state, :ok, nil, Codec.pack_read_address_response(state.address, pack_opts)}
  end

  def process_request(%Frame{func: 0x15, raw_data: <<_::48>> = new_addr_bcd}, state) do
    if state.allow_write_address do
      new_addr = BCD.decode_address(new_addr_bcd)
      pack_opts = [preamble_count: state.preamble_count]

      {%{state | address: new_addr}, :ok, nil,
       Codec.pack_frame(new_addr, 0x80 ||| 0x15, <<>>, pack_opts)}
    else
      service_error(state, 0x15, 0x04, :unauthorized)
    end
  end

  def process_request(
        %Frame{
          func: 0x14,
          raw_data:
            <<di_wire::bytes-size(4), req_password::bytes-size(4), req_operator::bytes-size(4),
              value::binary>>
        },
        state
      ) do
    di = DataId.from_wire_bytes(di_wire)

    case DataId.decode_value(di, value) do
      {:ok, parsed} ->
        handle_write_data(state, di, req_password, req_operator, parsed, value)

      {:error, _} ->
        {state, :invalid_payload, nil, nil}
    end
  end

  def process_request(%Frame{func: func}, state) when func in [0x14, 0x15],
    do: {state, :invalid_payload, nil, nil}

  def process_request(%Frame{func: 0x08}, state), do: {state, :broadcast, nil, nil}

  def process_request(%Frame{func: 0x16} = frame, state) do
    if BCD.broadcast_address?(frame.address) do
      {state, :broadcast, nil, nil}
    else
      pack_opts = [preamble_count: state.preamble_count]
      {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x16, <<>>, pack_opts)}
    end
  end

  def process_request(%Frame{func: 0x17, raw_data: <<z>>}, state) do
    case Codec.decode_baud_code(z) do
      {:ok, _baud} ->
        pack_opts = [preamble_count: state.preamble_count]
        {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x17, <<z>>, pack_opts)}

      {:error, _} ->
        service_error(state, 0x17, 0x08, :invalid_baud)
    end
  end

  def process_request(
        %Frame{
          func: 0x18,
          raw_data: <<_di_wire::bytes-size(4), old_pwd::bytes-size(4), new_pwd::bytes-size(4)>>
        },
        state
      ) do
    cond do
      state.write_mode == :read_only ->
        service_error(state, 0x18, 0x04, :read_only)

      not (is_nil(state.password) or state.password == old_pwd) ->
        service_error(state, 0x18, 0x04, :unauthorized)

      true ->
        next = if is_nil(state.password), do: state, else: %{state | password: new_pwd}
        pack_opts = [preamble_count: state.preamble_count]
        {next, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x18, new_pwd, pack_opts)}
    end
  end

  def process_request(
        %Frame{func: func, raw_data: <<req_pwd::bytes-size(4), req_op::bytes-size(4)>>},
        state
      )
      when func in [0x19, 0x1A] do
    cond do
      state.write_mode == :read_only ->
        service_error(state, func, 0x04, :read_only)

      not credentials_valid?(state, req_pwd, req_op) ->
        service_error(state, func, 0x04, :unauthorized)

      true ->
        pack_opts = [preamble_count: state.preamble_count]
        {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| func, <<>>, pack_opts)}
    end
  end

  def process_request(
        %Frame{
          func: 0x1B,
          raw_data: <<req_pwd::bytes-size(4), req_op::bytes-size(4), _event_di::bytes-size(4)>>
        },
        state
      ) do
    cond do
      state.write_mode == :read_only ->
        service_error(state, 0x1B, 0x04, :read_only)

      not credentials_valid?(state, req_pwd, req_op) ->
        service_error(state, 0x1B, 0x04, :unauthorized)

      true ->
        pack_opts = [preamble_count: state.preamble_count]
        {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x1B, <<>>, pack_opts)}
    end
  end

  def process_request(
        %Frame{
          func: 0x1C,
          raw_data: <<req_pwd::bytes-size(4), req_op::bytes-size(4), _ctrl_data::binary>>
        },
        state
      ) do
    cond do
      state.write_mode == :read_only ->
        service_error(state, 0x1C, 0x04, :read_only)

      not credentials_valid?(state, req_pwd, req_op) ->
        service_error(state, 0x1C, 0x04, :unauthorized)

      true ->
        pack_opts = [preamble_count: state.preamble_count]
        {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x1C, <<>>, pack_opts)}
    end
  end

  def process_request(%Frame{func: func}, state) when func in 0x17..0x1C,
    do: {state, :invalid_payload, nil, nil}

  def process_request(_other, state), do: {state, :unsupported_function, nil, nil}

  defp handle_write_data(%{write_mode: :read_only} = state, _di, _pwd, _op, _parsed, _raw) do
    service_error(state, 0x14, 0x04, :read_only)
  end

  defp handle_write_data(%{write_mode: :callback} = state, di, pwd, op, parsed, raw) do
    if not credentials_valid?(state, pwd, op) do
      service_error(state, 0x14, 0x04, :unauthorized)
    else
      invoke_write_callback(state, %{
        address: state.address,
        di: di,
        password: pwd,
        operator_code: op,
        value: parsed,
        raw_value: raw
      })
    end
  end

  defp handle_write_data(%{write_mode: :memory} = state, di, pwd, op, parsed, _raw) do
    if credentials_valid?(state, pwd, op) do
      pack_opts = [preamble_count: state.preamble_count]
      next = %{state | data: Map.put(state.data, di, parsed)}
      {next, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x14, <<>>, pack_opts)}
    else
      service_error(state, 0x14, 0x04, :unauthorized)
    end
  end

  @doc false
  def prepare_async_write_callback(
        %Frame{
          func: 0x14,
          raw_data:
            <<di_wire::bytes-size(4), req_password::bytes-size(4), req_operator::bytes-size(4),
              value::binary>>
        },
        %{write_mode: :callback, write_callback: cb} = state
      )
      when is_function(cb, 1) do
    di = DataId.from_wire_bytes(di_wire)

    case DataId.decode_value(di, value) do
      {:ok, parsed} ->
        if credentials_valid?(state, req_password, req_operator) do
          req = %{
            address: state.address,
            di: di,
            password: req_password,
            operator_code: req_operator,
            value: parsed,
            raw_value: value
          }

          {:async, cb, req}
        else
          {:sync, service_error(state, 0x14, 0x04, :unauthorized)}
        end

      {:error, _} ->
        {:sync, {state, :invalid_payload, nil, nil}}
    end
  end

  def prepare_async_write_callback(_frame, _state), do: :not_async

  @doc false
  def finish_write_callback(state, req, cb_result) do
    pack_opts = [preamble_count: state.preamble_count]

    case cb_result do
      :ok ->
        {state, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x14, <<>>, pack_opts)}

      {:ok, stored_value} ->
        next = %{state | data: Map.put(state.data, req.di, stored_value)}
        {next, :ok, nil, Codec.pack_frame(state.address, 0x80 ||| 0x14, <<>>, pack_opts)}

      {:error, error_code} when is_integer(error_code) and error_code in 0..255 ->
        service_error(state, 0x14, error_code, :callback_rejected)

      _other ->
        service_error(state, 0x14, 0x01, :callback_error)
    end
  end

  defp invoke_write_callback(%{write_callback: cb} = state, req) when is_function(cb, 1) do
    cb_result =
      try do
        cb.(req)
      rescue
        _ -> :callback_exception
      catch
        _, _ -> :callback_exception
      end

    finish_write_callback(state, req, cb_result)
  end

  defp invoke_write_callback(state, _req) do
    service_error(state, 0x14, 0x04, :unauthorized)
  end

  defp credentials_valid?(state, req_password, req_operator) do
    password_ok = is_nil(state.password) or state.password == req_password
    operator_ok = is_nil(state.operator_code) or state.operator_code == req_operator
    password_ok and operator_ok
  end

  defp service_error(state, func, code, outcome) do
    pack_opts = [preamble_count: state.preamble_count]
    {state, outcome, code, Codec.pack_error_response(state.address, func, code, pack_opts)}
  end

  @doc false
  def request_di(%Frame{func: 0x14, raw_data: <<di::bytes-size(4), _::binary>>}),
    do: DataId.from_wire_bytes(di)

  def request_di(frame), do: frame.di

  defp link_metadata(transport, uart_pid, telemetry_context) do
    Map.merge(telemetry_context, %{
      transport: Telemetry.transport_type(transport),
      role: :slave,
      slave_pid: self(),
      transport_pid: uart_pid
    })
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

  defp normalize_preamble_count(count) when is_integer(count) and count in 0..4, do: count

  defp normalize_preamble_count(other) do
    raise ArgumentError,
          "expected :preamble_count to be an integer in 0..4, got: #{inspect(other)}"
  end

  defp normalize_max_frame_data_bytes(bytes) when is_integer(bytes) and bytes in 1..196,
    do: bytes

  defp normalize_max_frame_data_bytes(other) do
    raise ArgumentError,
          "expected :max_frame_data_bytes to be an integer in 1..196, got: #{inspect(other)}"
  end

  defp normalize_bool(value, _key) when is_boolean(value), do: value

  defp normalize_bool(other, key) do
    raise ArgumentError, "expected #{inspect(key)} to be a boolean, got: #{inspect(other)}"
  end

  defp normalize_write_mode(mode) when mode in [:memory, :read_only, :callback], do: mode

  defp normalize_write_mode(other) do
    raise ArgumentError,
          "expected :write_mode to be :memory, :read_only, or :callback, got: #{inspect(other)}"
  end

  defp normalize_credential(nil, _key), do: nil
  defp normalize_credential(bin, _key) when is_binary(bin) and byte_size(bin) == 4, do: bin

  defp normalize_credential(other, key) do
    raise ArgumentError,
          "expected #{inspect(key)} to be nil or a 4-byte binary, got: #{inspect(other)}"
  end

  @doc false
  def default_meter_data do
    %{
      # Total Combined Active Energy: 1234.56 kWh
      0x00000000 => 1234.56,
      # Total Forward Active Energy: 1234.56 kWh
      0x00010000 => 1234.56,
      # Total Reverse Active Energy: 0.00 kWh
      0x00020000 => 0.00,
      # Voltage: 220.0 V
      0x02010100 => 220.0,
      # Current: 1.500 A
      0x02020100 => 1.500,
      # Active Power: 0.3300 kW
      0x02030000 => 0.3300,
      # Power Factor: 1.000
      0x02060000 => 1.000,
      # Grid Frequency: 50.00 Hz
      0x02800002 => 50.00,
      # Temperature: 25.0 ℃ (DL/T 645-2007 Table A.3: 0x02800007)
      0x02800007 => 25.0
    }
  end
end
