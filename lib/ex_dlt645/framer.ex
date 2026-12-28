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

  defstruct buffer: <<>>, telemetry: nil, max_preamble_bytes: 16

  @impl true
  def init(args) do
    opts = if is_list(args), do: args, else: []
    max_preamble = Keyword.get(opts, :max_preamble_bytes, 16)

    max_preamble =
      if is_integer(max_preamble) and max_preamble >= 0, do: max_preamble, else: 16

    {:ok, %__MODULE__{telemetry: Keyword.get(opts, :telemetry), max_preamble_bytes: max_preamble}}
  end

  @impl true
  def add_framing(data, state), do: {:ok, data, state}

  @impl true
  def remove_framing(data, state) do
    {{emitted, discarded}, buffer} =
      scan(state.buffer <> data, {[], %{}}, state.max_preamble_bytes)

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

  def frame_timeout(%__MODULE__{buffer: buffer, max_preamble_bytes: max_preamble} = state) do
    case resync_buffer(buffer, [], %{}, max_preamble) do
      {[], _counts, _trailing} ->
        report(state, %{partial_timeout_bytes: byte_size(buffer), partial_timeout: 1})
        {:ok, [{:partial, buffer}], %{state | buffer: <<>>}}

      {frames, counts, trailing} ->
        counts =
          if trailing != <<>> do
            counts
            |> Map.update(
              :partial_timeout_bytes,
              byte_size(trailing),
              &(&1 + byte_size(trailing))
            )
            |> Map.update(:partial_timeout, 1, &(&1 + 1))
          else
            counts
          end

        report(state, counts)

        emitted =
          Enum.reverse(frames) ++
            if(trailing != <<>>, do: [{:partial, trailing}], else: [])

        {:ok, emitted, %{state | buffer: <<>>}}
    end
  end

  @impl true
  def flush(direction, %__MODULE__{} = state) when direction in [:receive, :both] do
    if state.buffer != <<>>, do: report(state, %{flush_bytes: byte_size(state.buffer)})
    %{state | buffer: <<>>}
  end

  def flush(_direction, state), do: state

  # Internal scanner
  defp scan(<<>>, acc, _max_preamble), do: {acc, <<>>}

  # Skip leading 0xFE preambles while searching for 0x68, bounding consecutive 0xFE bytes
  defp scan(<<0xFE, _rest::binary>> = buffer, acc, max_preamble) do
    case preamble_end(buffer, 0) do
      {<<0x68, _::binary>> = candidate_start, offset} when offset > max_preamble ->
        dropped = offset - max_preamble
        trimmed_buffer = :binary.copy(<<0xFE>>, max_preamble) <> candidate_start
        acc = count_by(acc, :excess_preamble_bytes, dropped)
        scan_from_68(candidate_start, trimmed_buffer, max_preamble, acc, max_preamble)

      {<<0x68, _::binary>> = candidate_start, offset} ->
        scan_from_68(candidate_start, buffer, offset, acc, max_preamble)

      {<<>>, offset} when offset > max_preamble ->
        dropped = offset - max_preamble
        acc = count_by(acc, :excess_preamble_bytes, dropped)
        {acc, :binary.copy(<<0xFE>>, max_preamble)}

      {<<>>, _offset} ->
        {acc, buffer}

      {remaining, offset} ->
        scan(remaining, count_by(acc, :noise_bytes, offset), max_preamble)
    end
  end

  # Not starting with 0xFE: search for 0x68
  defp scan(<<0x68, _::binary>> = buffer, acc, max_preamble) do
    scan_from_68(buffer, buffer, 0, acc, max_preamble)
  end

  # Noise byte before 0x68/0xFE: drop one byte and resync
  defp scan(<<_noise, rest::binary>>, acc, max_preamble) do
    scan(rest, count(acc, :noise_bytes), max_preamble)
  end

  defp scan_from_68(from_68, full_buffer, prefix_len, acc, max_preamble) do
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
                scan(rest, {[candidate | frames], counters}, max_preamble)

              reason ->
                <<_start, next_buffer::binary>> = from_68
                scan(next_buffer, count(acc, reason), max_preamble)
            end
          end

        _ ->
          # Skip the preamble and rejected start byte before scanning again.
          <<_start, next_buffer::binary>> = from_68
          scan(next_buffer, count(acc, :bad_second_delimiter), max_preamble)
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

  defp count_by({frames, counts}, key, delta),
    do: {frames, Map.update(counts, key, delta, &(&1 + delta))}

  defp report(%{telemetry: metadata}, counts) when is_map(metadata) and map_size(counts) > 0 do
    Telemetry.emit([:framer, :discard], counts, metadata)
  end

  defp report(_state, _counts), do: :ok

  defp resync_buffer(<<>>, frames, counts, _max_preamble), do: {frames, counts, <<>>}

  defp resync_buffer(buffer, frames, counts, max_preamble) do
    case drop_stalled_head(buffer) do
      {:drop, dropped_bytes, rest} when rest != <<>> ->
        counts = Map.update(counts, :resync_dropped_bytes, dropped_bytes, &(&1 + dropped_bytes))
        {{new_frames, new_counts}, remaining} = scan(rest, {frames, counts}, max_preamble)

        cond do
          remaining == <<>> ->
            {new_frames, new_counts, <<>>}

          byte_size(remaining) < byte_size(buffer) and has_potential_frame?(remaining) ->
            resync_buffer(remaining, new_frames, new_counts, max_preamble)

          true ->
            {new_frames, new_counts, remaining}
        end

      _ ->
        {frames, counts, buffer}
    end
  end

  defp drop_stalled_head(<<0xFE, _::binary>> = buffer) do
    case preamble_end(buffer, 0) do
      {<<0x68, rest::binary>>, offset} -> {:drop, offset + 1, rest}
      {<<>>, _offset} -> :none
      {remaining, offset} -> {:drop, offset, remaining}
    end
  end

  defp drop_stalled_head(<<0x68, rest::binary>>), do: {:drop, 1, rest}
  defp drop_stalled_head(_), do: :none

  defp has_potential_frame?(buffer) do
    case drop_stalled_head(buffer) do
      {:drop, _dropped, rest} ->
        byte_size(rest) >= 12 and :binary.match(rest, <<0x68>>) != :nomatch

      _ ->
        false
    end
  end

  defp preamble_end(<<0xFE, rest::binary>>, offset), do: preamble_end(rest, offset + 1)
  defp preamble_end(rest, offset), do: {rest, offset}
end
