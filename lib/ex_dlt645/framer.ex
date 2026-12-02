defmodule ExDlt645.Framer do
  @moduledoc """
  `Circuits.UART.Framing` implementation for DL/T 645-2007 streams.

  Accumulates bytes, identifies `0xFE` preambles and `0x68` start delimiters,
  verifies the secondary delimiter `0x68`, deduces the expected frame length from
  the length field `L`, validates the modulo-256 checksum and `0x16` end delimiter,
  and resynchronizes byte-by-byte in the presence of noise.
  """

  @behaviour Circuits.UART.Framing

  alias ExDlt645.{Codec, Telemetry}

  defstruct buffer: <<>>, telemetry: nil

  @impl true
  def init(args) do
    {:ok, %__MODULE__{telemetry: if(is_list(args), do: args[:telemetry])}}
  end

  @impl true
  def add_framing(data, state), do: {:ok, data, state}

  @impl true
  def remove_framing(data, state) do
    {{emitted, discarded}, buffer} = scan(state.buffer <> data, {[], %{}})
    report(state, discarded)
    new_state = %{state | buffer: buffer}

    case emitted do
      [] -> {:in_frame, [], new_state}
      terms -> {:ok, Enum.reverse(terms), new_state}
    end
  end

  @impl true
  def frame_timeout(%__MODULE__{buffer: <<>>} = state) do
    {:ok, [], state}
  end

  def frame_timeout(state) do
    report(state, %{partial_timeout_bytes: byte_size(state.buffer), partial_timeout: 1})
    {:ok, [{:partial, state.buffer}], %{state | buffer: <<>>}}
  end

  @impl true
  def flush(direction, %__MODULE__{} = state) when direction in [:receive, :both] do
    if state.buffer != <<>>, do: report(state, %{flush_bytes: byte_size(state.buffer)})
    %{state | buffer: <<>>}
  end

  def flush(_direction, state), do: state

  # Internal scanner
  defp scan(<<>>, acc), do: {acc, <<>>}

  # Skip leading 0xFE preambles while searching for 0x68
  defp scan(<<0xFE, _rest::binary>> = buffer, acc) do
    case preamble_end(buffer, 0) do
      {<<0x68, _::binary>> = candidate_start, offset} ->
        scan_from_68(candidate_start, buffer, offset, acc)

      {<<>>, _offset} ->
        {acc, buffer}

      {remaining, _offset} ->
        scan(remaining, acc)
    end
  end

  # Not starting with 0xFE: search for 0x68
  defp scan(<<0x68, _::binary>> = buffer, acc) do
    scan_from_68(buffer, buffer, 0, acc)
  end

  # Noise byte before 0x68/0xFE: drop one byte and resync
  defp scan(<<_noise, rest::binary>>, acc) do
    scan(rest, count(acc, :noise_bytes))
  end

  defp scan_from_68(from_68, full_buffer, prefix_len, acc) do
    # Min length from 0x68: 0x68 + addr(6) + 0x68 + ctrl(1) + len(1) + cs(1) + 0x16 = 12 bytes
    if byte_size(from_68) < 10 do
      # Need at least 10 bytes to read `len` byte
      {acc, full_buffer}
    else
      case from_68 do
        <<0x68, _addr::bytes-size(6), 0x68, _ctrl, len, _rest_body::binary>> ->
          expected_from_68 = 10 + len + 2
          total_frame_len = prefix_len + expected_from_68

          if byte_size(full_buffer) < total_frame_len do
            # Full frame not arrived yet
            {acc, full_buffer}
          else
            <<candidate::bytes-size(^total_frame_len), rest::binary>> = full_buffer
            <<_prefix::bytes-size(^prefix_len), frame_body_with_cs_end::binary>> = candidate

            case validate_frame(frame_body_with_cs_end, len) do
              :ok ->
                {frames, counters} = acc
                scan(rest, {[candidate | frames], counters})

              reason ->
                <<_start, next_buffer::binary>> = from_68
                scan(next_buffer, count(acc, reason))
            end
          end

        _ ->
          # Skip the preamble and rejected start byte before scanning again.
          <<_start, next_buffer::binary>> = from_68
          scan(next_buffer, count(acc, :bad_second_delimiter))
      end
    end
  end

  defp validate_frame(frame, len) do
    body_size = 10 + len
    <<body::bytes-size(^body_size), cs, ending>> = frame

    cond do
      ending != 0x16 -> :bad_end_delimiter
      cs != Codec.checksum(body) -> :bad_checksum
      true -> :ok
    end
  end

  defp count({frames, counts}, key), do: {frames, Map.update(counts, key, 1, &(&1 + 1))}

  defp report(%{telemetry: metadata}, counts) when is_map(metadata) and map_size(counts) > 0 do
    Telemetry.emit([:framer, :discard], counts, metadata)
  end

  defp report(_state, _counts), do: :ok

  defp preamble_end(<<0xFE, rest::binary>>, offset), do: preamble_end(rest, offset + 1)
  defp preamble_end(rest, offset), do: {rest, offset}
end
