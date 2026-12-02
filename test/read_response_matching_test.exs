defmodule ExDlt645.ReadResponseMatchingTest do
  use ExUnit.Case, async: true

  alias ExDlt645.{Codec, DataId, Master}
  alias ExDlt645.Transport.Virtual

  test "read ignores a different meter error and a different data identifier" do
    tty = "virtual:read_response_#{System.unique_integer([:positive])}"
    address = "123456789012"
    wire = start_supervised!({Virtual, []})
    assert :ok = Virtual.open(wire, tty, [])
    master = start_supervised!({Master, [tty: tty, timeout: 1000]})

    pending = Task.async(fn -> Master.read_data(master, address, "02010100") end)
    assert {:ok, request} = Virtual.read(wire, 500)
    assert {:ok, %{dir: :master_to_slave}} = Codec.parse_frame(request)

    assert {:ok, volts} = DataId.encode_value(0x02010100, 220.0)
    assert {:ok, energy} = DataId.encode_value(0x00010000, 1234.56)

    wrong_meter = Codec.pack_error_response("123456789013", 0x11, 2)
    wrong_di = Codec.pack_read_response(address, 0x00010000, energy)
    expected = Codec.pack_read_response(address, 0x02010100, volts)

    assert :ok = Virtual.write(wire, wrong_meter <> wrong_di <> expected)
    assert {:ok, value} = Task.await(pending)
    assert value == 220.0
  end
end
