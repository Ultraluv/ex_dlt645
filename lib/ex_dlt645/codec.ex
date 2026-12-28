defmodule ExDlt645.Frame do
  @moduledoc "Represents a parsed or constructed DL/T 645-2007 frame."

  defstruct [
    :address,
    :ctrl,
    :func,
    :dir,
    is_error: false,
    has_next: false,
    di: nil,
    seq: nil,
    data: <<>>,
    data_parsed: nil,
    raw_data: <<>>,
    error_code: nil,
    preamble_count: 0
  ]

  @type t :: %__MODULE__{
          address: String.t(),
          ctrl: byte(),
          func: byte(),
          dir: :master_to_slave | :slave_to_master,
          is_error: boolean(),
          has_next: boolean(),
          di: non_neg_integer() | nil,
          seq: byte() | nil,
          data: binary(),
          data_parsed: term(),
          raw_data: binary(),
          error_code: byte() | nil,
          preamble_count: non_neg_integer()
        }
end

defmodule ExDlt645.Codec do
  @moduledoc """
  Pure functional packet encoder and decoder for DL/T 645-2007 frames.
  """

  import Bitwise

  alias ExDlt645.{BCD, DataId, Frame}

  # Control codes (Function Codes 0..31)
  @ctrl_sync_time 0x08
  @ctrl_read_data 0x11
  @ctrl_read_after 0x12
  @ctrl_read_addr 0x13
  @ctrl_write_data 0x14
  @ctrl_write_addr 0x15
  @ctrl_freeze 0x16
  @ctrl_modify_baud 0x17
  @ctrl_modify_pwd 0x18
  @ctrl_clear_demand 0x19
  @ctrl_clear_meter 0x1A
  @ctrl_clear_event 0x1B
  @ctrl_control 0x1C

  @ctrl_names %{
    @ctrl_sync_time => :sync_time,
    @ctrl_read_data => :read_data,
    @ctrl_read_after => :read_after,
    @ctrl_read_addr => :read_addr,
    @ctrl_write_data => :write_data,
    @ctrl_write_addr => :write_addr,
    @ctrl_freeze => :freeze,
    @ctrl_modify_baud => :modify_baud,
    @ctrl_modify_pwd => :modify_pwd,
    @ctrl_clear_demand => :clear_demand,
    @ctrl_clear_meter => :clear_meter,
    @ctrl_clear_event => :clear_event,
    @ctrl_control => :control
  }

  @doc "Returns the symbolic name of a DL/T 645 function code."
  @spec func_name(byte()) :: atom()
  def func_name(func), do: Map.get(@ctrl_names, func, :unknown)

  # DL/T 645-2007 Table 2 exception error bitmask (ERR)
  @error_bits [
    {0x01, :other_error},
    {0x02, :no_requested_data},
    {0x04, :password_error},
    {0x08, :baud_rate_cannot_change},
    {0x10, :timezone_overflow},
    {0x20, :day_period_overflow},
    {0x40, :tariff_overflow}
  ]

  @doc "Calculates the modulo 256 checksum over the given binary."
  @spec checksum(binary()) :: byte()
  def checksum(binary) when is_binary(binary) do
    binary
    |> :erlang.binary_to_list()
    |> Enum.sum()
    |> rem(256)
  end

  @doc "Adds 0x33 to each byte modulo 256."
  @spec add_33(binary()) :: binary()
  def add_33(binary) when is_binary(binary) do
    for <<b <- binary>>, into: <<>>, do: <<rem(b + 0x33, 256)>>
  end

  @doc "Subtracts 0x33 from each byte modulo 256."
  @spec sub_33(binary()) :: binary()
  def sub_33(binary) when is_binary(binary) do
    for <<b <- binary>>, into: <<>>, do: <<rem(b - 0x33 + 256, 256)>>
  end

  # =========================================================================
  # Packing API
  # =========================================================================

  @doc """
  Packs a read data request frame (0x11).
  """
  @spec pack_read_request(String.t(), non_neg_integer() | binary() | String.t(), keyword()) ::
          binary()
  def pack_read_request(address, di, opts \\ []) do
    di_wire = DataId.to_wire_bytes(di)
    pack_frame(address, @ctrl_read_data, di_wire, opts)
  end

  @doc """
  Packs a read subsequent/follow-up data request frame (0x12).
  `seq` is the 1-byte frame sequence number (`1..255`).
  """
  @spec pack_read_after_request(
          String.t(),
          non_neg_integer() | binary() | String.t(),
          byte(),
          keyword()
        ) :: binary()
  def pack_read_after_request(address, di, seq, opts \\ [])
      when is_integer(seq) and seq in 0..255 do
    di_wire = DataId.to_wire_bytes(di)
    pack_frame(address, @ctrl_read_after, <<di_wire::bytes-size(4), seq::8>>, opts)
  end

  @doc """
  Packs a read address request frame (0x13).
  Uses broadcast address `AAAAAAAAAAAA` by default.
  """
  @spec pack_read_address_request(keyword()) :: binary()
  def pack_read_address_request(opts \\ []) do
    pack_frame("AAAAAAAAAAAA", @ctrl_read_addr, <<>>, opts)
  end

  @doc """
  Packs a write data request frame (0x14).
  """
  @spec pack_write_request(
          String.t(),
          non_neg_integer() | binary() | String.t(),
          binary(),
          binary(),
          binary(),
          keyword()
        ) :: binary()
  def pack_write_request(
        address,
        di,
        data_payload,
        password \\ <<0, 0, 0, 0>>,
        operator_code \\ <<0, 0, 0, 0>>,
        opts \\ []
      ) do
    di_wire = DataId.to_wire_bytes(di)

    payload =
      <<di_wire::bytes-size(4), password::bytes-size(4), operator_code::bytes-size(4),
        data_payload::binary>>

    pack_frame(address, @ctrl_write_data, payload, opts)
  end

  @doc """
  Packs a write address request frame (0x15).
  """
  @spec pack_write_address_request(String.t(), String.t(), keyword()) :: binary()
  def pack_write_address_request(old_address, new_address, opts \\ []) do
    new_addr_bcd = BCD.encode_address(new_address)
    pack_frame(old_address, @ctrl_write_addr, new_addr_bcd, opts)
  end

  @doc """
  Packs a broadcast time calibration frame (0x08).
  Address is typically `999999999999`.
  """
  @spec pack_sync_time_request(NaiveDateTime.t() | DateTime.t(), keyword()) :: binary()
  def pack_sync_time_request(datetime, opts \\ []) do
    datetime_bytes = BCD.encode_datetime(datetime)
    pack_frame("999999999999", @ctrl_sync_time, datetime_bytes, opts)
  end

  # DL/T 645-2007 Section 6.5.6 baud rate feature byte (Z)
  @baud_codes %{
    600 => 0x02,
    1200 => 0x04,
    2400 => 0x08,
    4800 => 0x10,
    9600 => 0x20,
    19200 => 0x40
  }

  @code_to_baud Map.new(@baud_codes, fn {baud, code} -> {code, baud} end)

  @doc "Converts a standard DL/T 645-2007 baud rate (600..19200) to its feature byte `Z`."
  @spec baud_code(pos_integer()) :: {:ok, byte()} | {:error, :invalid_baud}
  def baud_code(baud) when is_map_key(@baud_codes, baud), do: {:ok, @baud_codes[baud]}
  def baud_code(_), do: {:error, :invalid_baud}

  @doc "Decodes a DL/T 645-2007 baud rate feature byte `Z` to bps."
  @spec decode_baud_code(byte()) :: {:ok, pos_integer()} | {:error, :invalid_baud_code}
  def decode_baud_code(code) when is_map_key(@code_to_baud, code), do: {:ok, @code_to_baud[code]}
  def decode_baud_code(_), do: {:error, :invalid_baud_code}

  @doc """
  Packs a freeze command frame (0x16).
  """
  @spec pack_freeze_request(String.t(), binary(), keyword()) :: binary()
  def pack_freeze_request(address, freeze_time_bytes, opts \\ []) do
    pack_frame(address, @ctrl_freeze, freeze_time_bytes, opts)
  end

  @doc """
  Packs a modify communication baud rate request frame (0x17).
  `baud_or_z` may be a standard baud rate (`600`, `1200`, `2400`, `4800`, `9600`, `19200`)
  or a raw 1-byte feature code `Z` (`0x02`, `0x04`, `0x08`, `0x10`, `0x20`, `0x40`).
  """
  @spec pack_modify_baud_request(String.t(), pos_integer(), keyword()) :: binary()
  def pack_modify_baud_request(address, baud_or_z, opts \\ []) do
    z =
      case baud_code(baud_or_z) do
        {:ok, code} -> code
        {:error, _} when is_integer(baud_or_z) and baud_or_z in 0..255 -> baud_or_z
        _ -> raise ArgumentError, "invalid baud rate or feature byte: #{inspect(baud_or_z)}"
      end

    pack_frame(address, @ctrl_modify_baud, <<z::8>>, opts)
  end

  @doc """
  Packs a modify password request frame (0x18).
  """
  @spec pack_modify_password_request(
          String.t(),
          non_neg_integer() | binary() | String.t(),
          binary(),
          binary(),
          keyword()
        ) :: binary()
  def pack_modify_password_request(address, di, old_password, new_password, opts \\ [])
      when byte_size(old_password) == 4 and byte_size(new_password) == 4 do
    di_wire = DataId.to_wire_bytes(di)

    payload =
      <<di_wire::bytes-size(4), old_password::bytes-size(4), new_password::bytes-size(4)>>

    pack_frame(address, @ctrl_modify_pwd, payload, opts)
  end

  @doc """
  Packs a clear maximum demand request frame (0x19).
  """
  @spec pack_clear_demand_request(String.t(), binary(), binary(), keyword()) :: binary()
  def pack_clear_demand_request(
        address,
        password \\ <<0, 0, 0, 0>>,
        operator_code \\ <<0, 0, 0, 0>>,
        opts \\ []
      )
      when byte_size(password) == 4 and byte_size(operator_code) == 4 do
    pack_frame(
      address,
      @ctrl_clear_demand,
      <<password::bytes-size(4), operator_code::bytes-size(4)>>,
      opts
    )
  end

  @doc """
  Packs a clear meter request frame (0x1A).
  """
  @spec pack_clear_meter_request(String.t(), binary(), binary(), keyword()) :: binary()
  def pack_clear_meter_request(
        address,
        password \\ <<0, 0, 0, 0>>,
        operator_code \\ <<0, 0, 0, 0>>,
        opts \\ []
      )
      when byte_size(password) == 4 and byte_size(operator_code) == 4 do
    pack_frame(
      address,
      @ctrl_clear_meter,
      <<password::bytes-size(4), operator_code::bytes-size(4)>>,
      opts
    )
  end

  @doc """
  Packs a clear event request frame (0x1B).
  `event_di` defaults to `0xFFFFFFFF` (clear all events).
  """
  @spec pack_clear_event_request(
          String.t(),
          binary(),
          binary(),
          non_neg_integer() | binary() | String.t(),
          keyword()
        ) :: binary()
  def pack_clear_event_request(
        address,
        password \\ <<0, 0, 0, 0>>,
        operator_code \\ <<0, 0, 0, 0>>,
        event_di \\ 0xFFFFFFFF,
        opts \\ []
      )
      when byte_size(password) == 4 and byte_size(operator_code) == 4 do
    di_wire = DataId.to_wire_bytes(event_di)

    payload =
      <<password::bytes-size(4), operator_code::bytes-size(4), di_wire::bytes-size(4)>>

    pack_frame(address, @ctrl_clear_event, payload, opts)
  end

  @doc """
  Packs a control command frame (0x1C: trip/close relay, alarm, power-keep).
  """
  @spec pack_control_request(String.t(), binary(), binary(), binary(), keyword()) :: binary()
  def pack_control_request(
        address,
        control_data,
        password \\ <<0, 0, 0, 0>>,
        operator_code \\ <<0, 0, 0, 0>>,
        opts \\ []
      )
      when is_binary(control_data) and byte_size(password) == 4 and byte_size(operator_code) == 4 do
    payload =
      <<password::bytes-size(4), operator_code::bytes-size(4), control_data::binary>>

    pack_frame(address, @ctrl_control, payload, opts)
  end

  @doc """
  Packs a normal response frame for read data (0x91, or 0xB1 when `has_next: true`).
  """
  @spec pack_read_response(String.t(), non_neg_integer() | binary(), binary(), keyword()) ::
          binary()
  def pack_read_response(address, di, value_bytes, opts \\ []) do
    di_wire = DataId.to_wire_bytes(di)
    payload = di_wire <> value_bytes
    next_flag = if Keyword.get(opts, :has_next, false), do: 0x20, else: 0x00
    ctrl = 0x80 ||| next_flag ||| @ctrl_read_data
    pack_frame(address, ctrl, payload, opts)
  end

  @doc """
  Packs a normal response frame for read subsequent data (0x92, or 0xB2 when `has_next: true`).
  The trailing 1-byte `seq` is appended after `value_bytes` per DL/T 645-2007.
  """
  @spec pack_read_after_response(
          String.t(),
          non_neg_integer() | binary(),
          binary(),
          byte(),
          keyword()
        ) :: binary()
  def pack_read_after_response(address, di, value_bytes, seq, opts \\ [])
      when is_integer(seq) and seq in 0..255 do
    di_wire = DataId.to_wire_bytes(di)
    payload = <<di_wire::bytes-size(4), value_bytes::binary, seq::8>>
    next_flag = if Keyword.get(opts, :has_next, false), do: 0x20, else: 0x00
    ctrl = 0x80 ||| next_flag ||| @ctrl_read_after
    pack_frame(address, ctrl, payload, opts)
  end

  @doc """
  Packs a normal response frame for read address (0x93).
  """
  @spec pack_read_address_response(String.t(), keyword()) :: binary()
  def pack_read_address_response(address, opts \\ []) do
    addr_bcd = BCD.encode_address(address)
    ctrl = 0x80 ||| @ctrl_read_addr
    pack_frame(address, ctrl, addr_bcd, opts)
  end

  @doc """
  Packs an abnormal/error response frame.
  Bit 6 of control code is set (0xC0 | func), and payload contains the 1-byte error code.
  """
  @spec pack_error_response(String.t(), byte(), byte(), keyword()) :: binary()
  def pack_error_response(address, func, error_code, opts \\ []) do
    ctrl = 0xC0 ||| (func &&& 0x1F)
    pack_frame(address, ctrl, <<error_code>>, opts)
  end

  @doc """
  Generic frame packer.
  """
  @spec pack_frame(String.t(), byte(), binary(), keyword()) :: binary()
  def pack_frame(address, ctrl, payload, opts \\ []) do
    preamble_count = Keyword.get(opts, :preamble_count, 4)
    preamble = :binary.copy(<<0xFE>>, preamble_count)

    addr_bcd = BCD.encode_address(address)
    encoded_payload = add_33(payload)
    len = byte_size(encoded_payload)

    if len > 255 do
      raise ArgumentError, "DL/T 645 payload length #{len} exceeds maximum 255 bytes"
    end

    body = <<0x68, addr_bcd::bytes-size(6), 0x68, ctrl, len, encoded_payload::binary>>
    cs = checksum(body)

    <<preamble::binary, body::binary, cs, 0x16>>
  end

  # =========================================================================
  # Parsing API
  # =========================================================================

  @doc """
  Parses a complete DL/T 645-2007 frame binary.
  Returns `{:ok, %ExDlt645.Frame{}}` or `{:error, reason}`.
  """
  @spec parse_frame(binary()) :: {:ok, Frame.t()} | {:error, term()}
  def parse_frame(binary) when is_binary(binary) do
    # Discard leading 0xFE preambles
    {preambles, rest} = split_preambles(binary, 0)

    case rest do
      <<0x68, addr_bytes::bytes-size(6), 0x68, ctrl::8, len::8, rest_data::binary>> ->
        expected_remaining = len + 2

        case rest_data do
          <<encoded_payload::bytes-size(^len), cs::8, 0x16>> ->
            # Validate checksum
            body = <<0x68, addr_bytes::bytes-size(6), 0x68, ctrl, len, encoded_payload::binary>>
            calculated_cs = checksum(body)

            if calculated_cs == cs do
              build_frame(preambles, addr_bytes, ctrl, encoded_payload)
            else
              {:error, {:checksum_mismatch, calculated: calculated_cs, received: cs}}
            end

          _ when byte_size(rest_data) == expected_remaining ->
            {:error, :invalid_end_delimiter}

          _ ->
            {:error, :invalid_length}
        end

      _ ->
        {:error, :invalid_frame_format}
    end
  end

  @doc false
  def parse_frame(binary, metadata) do
    result = parse_frame(binary)
    {status, kind, reason, frame_meta} = decode_observation(result)

    ExDlt645.Telemetry.emit(
      [:frame, :decode],
      %{count: 1, bytes: byte_size(binary)},
      Map.merge(
        metadata,
        Map.merge(frame_meta, %{decode_status: status, value_kind: kind, reason: reason})
      )
    )

    result
  end

  defp decode_observation({:error, reason}), do: {:error, :none, reason, %{}}

  defp decode_observation({:ok, frame}) do
    frame_meta = %{
      direction: frame.dir,
      frame_address: frame.address,
      frame_func: frame.func,
      frame_di: frame.di,
      meter_error_code: frame.error_code
    }

    {status, kind, reason} =
      cond do
        frame.is_error -> {:meter_error, :none, nil}
        frame.dir == :master_to_slave -> {:ok, :request, nil}
        frame.func in [@ctrl_read_data, @ctrl_read_after] -> read_decode_observation(frame)
        true -> {:ok, value_kind(frame.data_parsed), nil}
      end

    {status, kind, reason, frame_meta}
  end

  defp read_decode_observation(%Frame{di: nil}), do: {:error, :none, :missing_di}

  defp read_decode_observation(%Frame{has_next: true} = frame),
    do: {:ok, value_kind(frame.data_parsed), nil}

  defp read_decode_observation(%Frame{func: @ctrl_read_after} = frame),
    do: {:ok, value_kind(frame.data_parsed), nil}

  defp read_decode_observation(frame) do
    kind = value_kind(frame.data_parsed)
    size = byte_size(frame.data)

    case DataId.lookup(frame.di) do
      {:error, :unknown_di} ->
        {:unknown_di, kind, nil}

      {:ok, %{format: :block, params: %{item_length: item_len, count: :variable}}}
      when size < item_len or rem(size, item_len) != 0 ->
        {:error, kind, :invalid_block_length}

      {:ok, %{length: length, format: format}}
      when length > 0 and size < length and format not in [:ascii, :hex, :raw] ->
        {:error, kind, :short_value}

      {:ok, %{length: length, format: format}}
      when length > 0 and size > length and format not in [:ascii, :hex, :raw] ->
        {:error, kind, :long_value}

      {:ok, _} ->
        {:ok, kind, nil}
    end
  end

  defp value_kind(nil), do: :none
  defp value_kind(value) when is_number(value), do: :number
  defp value_kind(value) when is_binary(value), do: :binary
  defp value_kind(_value), do: :structured

  defp build_frame(preamble_count, addr_bytes, ctrl, encoded_payload) do
    address = BCD.decode_address(addr_bytes)
    dir = if (ctrl &&& 0x80) != 0, do: :slave_to_master, else: :master_to_slave
    is_error = (ctrl &&& 0x40) != 0
    has_next = (ctrl &&& 0x20) != 0
    func = ctrl &&& 0x1F

    raw_data = sub_33(encoded_payload)

    cond do
      is_error ->
        error_code = if byte_size(raw_data) >= 1, do: :binary.first(raw_data), else: 0

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: true,
           has_next: has_next,
           raw_data: raw_data,
           error_code: error_code,
           preamble_count: preamble_count
         }}

      func == @ctrl_read_data and dir == :master_to_slave and byte_size(raw_data) >= 4 ->
        <<di_wire::bytes-size(4), extra::binary>> = raw_data
        di = DataId.from_wire_bytes(di_wire)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           di: di,
           data: extra,
           data_parsed: nil,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_read_data and dir == :slave_to_master and byte_size(raw_data) >= 4 ->
        <<di_wire::bytes-size(4), value_bytes::binary>> = raw_data
        di = DataId.from_wire_bytes(di_wire)

        with {:ok, parsed_val} <- decode_read_payload(di, value_bytes, has_next) do
          {:ok,
           %Frame{
             address: address,
             ctrl: ctrl,
             func: func,
             dir: dir,
             is_error: false,
             has_next: has_next,
             di: di,
             data: value_bytes,
             data_parsed: parsed_val,
             raw_data: raw_data,
             preamble_count: preamble_count
           }}
        end

      func == @ctrl_read_after and dir == :master_to_slave and byte_size(raw_data) == 5 ->
        <<di_wire::bytes-size(4), seq::8>> = raw_data
        di = DataId.from_wire_bytes(di_wire)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           di: di,
           seq: seq,
           data: <<>>,
           data_parsed: nil,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_read_after and dir == :slave_to_master and byte_size(raw_data) >= 5 ->
        <<di_wire::bytes-size(4), body::binary>> = raw_data
        di = DataId.from_wire_bytes(di_wire)
        val_len = byte_size(body) - 1
        <<value_bytes::bytes-size(^val_len), seq::8>> = body

        with {:ok, parsed_val} <- decode_read_payload(di, value_bytes, true) do
          {:ok,
           %Frame{
             address: address,
             ctrl: ctrl,
             func: func,
             dir: dir,
             is_error: false,
             has_next: has_next,
             di: di,
             seq: seq,
             data: value_bytes,
             data_parsed: parsed_val,
             raw_data: raw_data,
             preamble_count: preamble_count
           }}
        end

      func == @ctrl_read_addr and dir == :slave_to_master and byte_size(raw_data) == 6 ->
        reported_address = BCD.decode_address(raw_data)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           data: raw_data,
           data_parsed: reported_address,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_write_data and dir == :master_to_slave and byte_size(raw_data) >= 12 ->
        <<di_wire::bytes-size(4), _pwd::bytes-size(4), _op::bytes-size(4), value_bytes::binary>> =
          raw_data

        di = DataId.from_wire_bytes(di_wire)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           di: di,
           data: value_bytes,
           data_parsed: value_bytes,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_write_addr and dir == :master_to_slave and byte_size(raw_data) == 6 ->
        new_address = BCD.decode_address(raw_data)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           data: raw_data,
           data_parsed: new_address,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_sync_time and dir == :master_to_slave and byte_size(raw_data) == 6 ->
        parsed_dt =
          case BCD.decode_datetime(raw_data) do
            {:ok, dt} -> dt
            {:error, _} -> raw_data
          end

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           data: raw_data,
           data_parsed: parsed_dt,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_modify_baud and byte_size(raw_data) == 1 ->
        <<z>> = raw_data

        parsed_baud =
          case decode_baud_code(z) do
            {:ok, baud} -> baud
            {:error, _} -> z
          end

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           data: raw_data,
           data_parsed: parsed_baud,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_modify_pwd and dir == :master_to_slave and byte_size(raw_data) == 12 ->
        <<di_wire::bytes-size(4), _old_pwd::bytes-size(4), new_pwd::bytes-size(4)>> = raw_data
        di = DataId.from_wire_bytes(di_wire)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           di: di,
           data: new_pwd,
           data_parsed: new_pwd,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      func == @ctrl_clear_event and dir == :master_to_slave and byte_size(raw_data) == 12 ->
        <<_pwd::bytes-size(4), _op::bytes-size(4), di_wire::bytes-size(4)>> = raw_data
        di = DataId.from_wire_bytes(di_wire)

        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           di: di,
           data: raw_data,
           data_parsed: di,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}

      true ->
        {:ok,
         %Frame{
           address: address,
           ctrl: ctrl,
           func: func,
           dir: dir,
           is_error: false,
           has_next: has_next,
           data: raw_data,
           data_parsed: raw_data,
           raw_data: raw_data,
           preamble_count: preamble_count
         }}
    end
  end

  defp decode_read_payload(di, value_bytes, false) do
    DataId.decode_value(di, value_bytes)
  end

  # In multi-frame responses (`has_next: true` or `0x12`), individual chunks may be
  # partial fragments that only decode cleanly after reassembly.
  defp decode_read_payload(di, value_bytes, true) do
    case DataId.decode_value(di, value_bytes) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, _} -> {:ok, value_bytes}
    end
  end

  defp split_preambles(<<0xFE, rest::binary>>, count), do: split_preambles(rest, count + 1)
  defp split_preambles(binary, count), do: {count, binary}

  @doc """
  Decodes a DL/T 645-2007 1-byte exception error bitmask (ERR) into a list of all active error flags.

  ## Examples

      iex> ExDlt645.Codec.error_reasons(0x02)
      [:no_requested_data]

      iex> ExDlt645.Codec.error_reasons(0x06)
      [:no_requested_data, :password_error]
  """
  @spec error_reasons(byte()) :: [atom()]
  def error_reasons(code) when is_integer(code) and code in 0..255 do
    for {mask, reason} <- @error_bits, (code &&& mask) != 0, do: reason
  end

  @doc """
  Translates a DL/T 645-2007 1-byte exception error code (ERR) to a readable reason.

  Returns a single atom when one standard bit is set, a list of atoms when multiple
  bits are set simultaneously, or `{:unknown_error, code}` otherwise.
  """
  @spec error_reason(byte()) :: atom() | [atom()] | {:unknown_error, byte()}
  def error_reason(code) when is_integer(code) and code in 0..255 do
    case error_reasons(code) do
      [single] when (code &&& 0x80) == 0 -> single
      [_ | _] = multiple when (code &&& 0x80) == 0 -> multiple
      _ -> {:unknown_error, code}
    end
  end
end
