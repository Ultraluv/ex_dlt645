defmodule ExDlt645.CodecTest do
  use ExUnit.Case, async: true
  alias ExDlt645.{Codec, Frame}

  describe "low-level helpers" do
    test "+0x33 and -0x33 conversions" do
      original = <<0x00, 0x11, 0xCC, 0xFF>>
      added = Codec.add_33(original)
      assert added == <<0x33, 0x44, 0xFF, 0x32>>
      assert Codec.sub_33(added) == original
    end

    test "checksum calculation" do
      body =
        <<0x68, 0x12, 0x90, 0x78, 0x56, 0x34, 0x12, 0x68, 0x11, 0x04, 0x33, 0x33, 0x34, 0x33>>

      expected_cs = body |> :erlang.binary_to_list() |> Enum.sum() |> rem(256)
      assert Codec.checksum(body) == expected_cs
    end
  end

  describe "frame packing and parsing" do
    test "packs and parses read data request" do
      addr = "123456789012"
      di = 0x00010000

      packet = Codec.pack_read_request(addr, di, preamble_count: 4)

      # 4 preambles + 12 frame min + 4 data bytes = 20 bytes
      assert byte_size(packet) == 20
      assert String.starts_with?(packet, <<0xFE, 0xFE, 0xFE, 0xFE, 0x68>>)
      assert String.ends_with?(packet, <<0x16>>)

      {:ok, %Frame{} = frame} = Codec.parse_frame(packet)
      assert frame.address == addr
      assert frame.func == 0x11
      assert frame.dir == :master_to_slave
      assert frame.is_error == false
      assert frame.di == di
      assert frame.preamble_count == 4
    end

    test "packs and parses read data normal response" do
      addr = "123456789012"
      di = 0x00010000
      # 1234.56 kWh
      val_bytes = <<0x56, 0x34, 0x12, 0x00>>

      packet = Codec.pack_read_response(addr, di, val_bytes, preamble_count: 2)
      {:ok, %Frame{} = frame} = Codec.parse_frame(packet)

      assert frame.address == addr
      assert frame.func == 0x11
      assert frame.dir == :slave_to_master
      assert frame.is_error == false
      assert frame.di == di
      assert frame.data == val_bytes
      assert frame.data_parsed == 1234.56
      assert frame.preamble_count == 2
    end

    test "packs and parses read address request and response" do
      req_packet = Codec.pack_read_address_request(preamble_count: 0)
      {:ok, req_frame} = Codec.parse_frame(req_packet)
      assert req_frame.address == "AAAAAAAAAAAA"
      assert req_frame.func == 0x13
      assert req_frame.dir == :master_to_slave

      resp_packet = Codec.pack_read_address_response("123456789012", preamble_count: 1)
      {:ok, resp_frame} = Codec.parse_frame(resp_packet)
      assert resp_frame.address == "123456789012"
      assert resp_frame.func == 0x13
      assert resp_frame.dir == :slave_to_master
      assert resp_frame.data_parsed == "123456789012"
    end

    test "packs and parses error response and bitmask error codes (DL/T 645-2007 Table 2)" do
      addr = "123456789012"
      packet = Codec.pack_error_response(addr, 0x11, 0x02, preamble_count: 0)
      {:ok, %Frame{} = frame} = Codec.parse_frame(packet)

      assert frame.address == addr
      assert frame.func == 0x11
      assert frame.dir == :slave_to_master
      assert frame.is_error == true
      assert frame.error_code == 0x02
      assert Codec.error_reason(0x02) == :no_requested_data
      assert Codec.error_reasons(0x02) == [:no_requested_data]

      # Multi-bit ERR bitmask (0x02 | 0x04 = 0x06)
      assert Codec.error_reasons(0x06) == [:no_requested_data, :password_error]
      assert Codec.error_reason(0x06) == [:no_requested_data, :password_error]
      assert Codec.error_reason(0x20) == :day_period_overflow
      assert Codec.error_reason(0x40) == :tariff_overflow
      assert Codec.error_reason(0x00) == {:unknown_error, 0x00}
    end

    test "packs and parses 0x12 read-after request and response with SEQ" do
      addr = "123456789012"
      di = 0x0001FF00

      req = Codec.pack_read_after_request(addr, di, 2, preamble_count: 0)
      assert {:ok, %Frame{} = req_frame} = Codec.parse_frame(req)
      assert req_frame.func == 0x12
      assert req_frame.dir == :master_to_slave
      assert req_frame.di == di
      assert req_frame.seq == 2
      assert req_frame.data_parsed == nil

      chunk = <<0x56, 0x34, 0x12, 0x00>>
      resp = Codec.pack_read_after_response(addr, di, chunk, 2, has_next: true, preamble_count: 0)
      assert {:ok, %Frame{} = resp_frame} = Codec.parse_frame(resp)
      assert resp_frame.func == 0x12
      assert resp_frame.dir == :slave_to_master
      assert resp_frame.has_next == true
      assert resp_frame.di == di
      assert resp_frame.seq == 2
      assert resp_frame.data == chunk
      assert resp_frame.data_parsed == [1234.56]
    end

    test "populates di and data_parsed on 0x11, 0x14, 0x15, and 0x08 master requests" do
      addr = "123456789012"

      {:ok, read_req} = Codec.parse_frame(Codec.pack_read_request(addr, 0x02010100))
      assert read_req.di == 0x02010100
      assert read_req.data_parsed == nil

      {:ok, write_req} =
        Codec.parse_frame(Codec.pack_write_request(addr, 0x02010100, <<0x00, 0x22>>))

      assert write_req.di == 0x02010100
      assert write_req.data == <<0x00, 0x22>>

      {:ok, waddr_req} =
        Codec.parse_frame(Codec.pack_write_address_request(addr, "000000000099"))

      assert waddr_req.data_parsed == "000000000099"

      dt = ~N[2026-12-28 10:30:45]
      {:ok, sync_req} = Codec.parse_frame(Codec.pack_sync_time_request(dt))
      assert sync_req.data_parsed == dt
    end

    test "rejects payload exceeding 255 bytes in pack_frame" do
      assert_raise ArgumentError, ~r/exceeds maximum 255 bytes/, fn ->
        Codec.pack_frame("123456789012", 0x11, :binary.copy(<<0>>, 256))
      end
    end

    test "detects checksum mismatch" do
      packet = Codec.pack_read_address_request(preamble_count: 0)
      # Tamper with the checksum byte (second to last)
      size = byte_size(packet)
      tampered = binary_part(packet, 0, size - 2) <> <<0x00, 0x16>>
      assert {:error, {:checksum_mismatch, _}} = Codec.parse_frame(tampered)
    end
  end
end
