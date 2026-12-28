# Protocol decoder and framer fuzzing harness for ex_dlt645.
#
# Phases:
#   1. Pure random binary fuzzing across all decoders
#   2. Structure-aware mutated frames (valid/invalid CS & end delimiters)
#   3. Known-DI response frames with random payloads (hits all DataId format parsers)
#   4. Stateful multi-chunk streaming Framer fuzzing (noise + split frames + timeouts)
#
# Run with: mix run fuzz/fuzz_decoders.exs [iterations]

alias ExDlt645.{BCD, Codec, DataId, Framer}

iters = System.argv() |> List.first("1000") |> String.to_integer()

sample_dis = [
  0x00000000,
  0x0000FF00,
  0x00010000,
  0x0001FF00,
  0x01010000,
  0x0101FF00,
  0x02010100,
  0x0201FF00,
  0x02020100,
  0x0202FF00,
  0x02030000,
  0x0203FF00,
  0x02060000,
  0x0206FF00,
  0x02800001,
  0x02800002,
  0x02800007,
  0x0280000A,
  0x04000101,
  0x04000102,
  0x04000306,
  0x04000307,
  0x04000401,
  0x04000403,
  0x04000501,
  0x040005FF,
  0x04000B01,
  0x03010000,
  0x03110001,
  0x05060001,
  0x05060101,
  0x05011001
]

decoders = [
  {:parse_frame, &Codec.parse_frame/1},
  {:framer,
   fn bin ->
     {:ok, state} = Framer.init([])
     Framer.remove_framing(bin, state)
   end},
  {:bcd_datetime, &BCD.decode_datetime/1},
  {:bcd_datetime_min, &BCD.decode_datetime_min/1},
  {:bcd_time, &BCD.decode_time/1},
  {:data_id_decode,
   fn bin ->
     di = Enum.random(sample_dis)
     DataId.decode_value(di, bin)
   end}
]

# Phase 1: Pure random binary fuzzing
for _ <- 1..iters do
  len = :rand.uniform(128) - 1
  bin = :crypto.strong_rand_bytes(len)

  Enum.each(decoders, fn {name, fun} ->
    try do
      _ = fun.(bin)
    rescue
      e ->
        IO.puts("CRASH in #{name} on random #{inspect(bin)}: #{Exception.message(e)}")
        System.halt(1)
    end
  end)
end

# Phase 2: Structure-aware mutated frames (both valid 0x16 and mutated end byte)
for _ <- 1..iters do
  addr = :crypto.strong_rand_bytes(6)
  ctrl = :rand.uniform(256) - 1
  payload_len = :rand.uniform(32) - 1
  payload = :crypto.strong_rand_bytes(payload_len)
  body = <<0x68, addr::bytes-size(6), 0x68, ctrl, payload_len, payload::binary>>
  cs = if :rand.uniform(4) == 1, do: :rand.uniform(256) - 1, else: Codec.checksum(body)
  end_byte = if :rand.uniform(4) == 1, do: :rand.uniform(256) - 1, else: 0x16
  preambles = :binary.copy(<<0xFE>>, :rand.uniform(5) - 1)
  frame = <<preambles::binary, body::binary, cs, end_byte>>

  try do
    _ = Codec.parse_frame(frame)
    {:ok, state} = Framer.init([])
    _ = Framer.remove_framing(frame, state)
  rescue
    e ->
      IO.puts("CRASH on mutated frame #{inspect(frame)}: #{Exception.message(e)}")
      System.halt(1)
  end
end

# Phase 3: Known-DI read response frames with random value payloads
for _ <- 1..iters do
  di = Enum.random(sample_dis)
  di_wire = DataId.to_wire_bytes(di)
  val_len = Enum.random([0, 1, 2, 3, 4, 5, 6, 8, 12, 32])
  val_bytes = :crypto.strong_rand_bytes(val_len)
  payload = Codec.add_33(di_wire <> val_bytes)
  addr = :crypto.strong_rand_bytes(6)
  ctrl = Enum.random([0x11, 0x91, 0x92, 0xD1])
  len = byte_size(payload)
  body = <<0x68, addr::bytes-size(6), 0x68, ctrl, len, payload::binary>>
  cs = Codec.checksum(body)
  frame = <<body::binary, cs, 0x16>>

  try do
    _ = Codec.parse_frame(frame)
  rescue
    e ->
      IO.puts("CRASH on known-DI frame (DI=0x#{Integer.to_string(di, 16)}): #{Exception.message(e)}")
      System.halt(1)
  end
end

# Phase 4: Stateful multi-chunk streaming Framer fuzzing
{:ok, initial_framer} = Framer.init([])

Enum.reduce(1..iters, initial_framer, fn i, fstate ->
  chunk =
    case rem(i, 5) do
      0 ->
        # Inject a real valid frame amidst noise
        Codec.pack_read_request("123456789012", Enum.random(sample_dis), preamble_count: 2)

      _ ->
        :crypto.strong_rand_bytes(:rand.uniform(32))
    end

  try do
    {_, _frames, next_state} = Framer.remove_framing(chunk, fstate)

    if rem(i, 50) == 0 do
      {:ok, _partial, flushed_state} = Framer.frame_timeout(next_state)
      flushed_state
    else
      next_state
    end
  rescue
    e ->
      IO.puts("CRASH in streaming Framer on chunk #{inspect(chunk)}: #{Exception.message(e)}")
      System.halt(1)
  end
end)

total_cases = iters * (length(decoders) + 4)

IO.puts(
  "Fuzzing passed: #{iters} iterations (#{total_cases} total fuzz cases across 4 phases) with 0 crashes!"
)
