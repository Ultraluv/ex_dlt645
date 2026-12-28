defmodule ExDlt645.Issue34Test do
  use ExUnit.Case, async: false

  alias ExDlt645.{Codec, Framer, Master, Slave, TcpServer}

  test "Framer bounds consecutive 0xFE preamble bytes and still decodes a following valid frame" do
    {:ok, state} = Framer.init(max_preamble_bytes: 8)

    # Feed 1 MB of 0xFE bytes in chunks
    chunk = :binary.copy(<<0xFE>>, 65_536)

    state =
      Enum.reduce(1..16, state, fn _, acc ->
        {:in_frame, [], next} = Framer.remove_framing(chunk, acc)
        assert byte_size(next.buffer) <= 8
        next
      end)

    assert byte_size(state.buffer) == 8

    # Follow with a valid read-address frame (no extra preamble needed, or with preamble)
    valid = Codec.pack_read_address_request(preamble_count: 0)
    {:ok, [framed], final_state} = Framer.remove_framing(valid, state)
    assert byte_size(final_state.buffer) == 0
    assert {:ok, frame} = Codec.parse_frame(framed)
    assert frame.func == 0x13
  end

  test "TcpServer executes slow write_callback asynchronously without blocking reads or set_values" do
    test_pid = self()

    {:ok, server} =
      TcpServer.start_link(
        port: 0,
        address: "000000000001",
        write_mode: :callback,
        write_callback: fn req ->
          send(test_pid, {:write_started, req.di})
          Process.sleep(400)
          {:ok, req.value}
        end
      )

    on_exit(fn -> if Process.alive?(server), do: TcpServer.stop(server) end)
    %{port: port} = TcpServer.state(server)

    {:ok, writer} = Master.start_link(tty: "tcp://127.0.0.1:#{port}")
    {:ok, reader} = Master.start_link(tty: "tcp://127.0.0.1:#{port}")
    on_exit(fn -> if Process.alive?(writer), do: Master.stop(writer) end)
    on_exit(fn -> if Process.alive?(reader), do: Master.stop(reader) end)

    {:ok, encoded} = ExDlt645.DataId.encode_value(0x02010100, 231.5)

    write_task =
      Task.async(fn ->
        Master.write_data(
          writer,
          "000000000001",
          0x02010100,
          encoded,
          password: <<0, 0, 0, 0>>,
          operator_code: <<0, 0, 0, 0>>,
          timeout: 2_000
        )
      end)

    assert_receive {:write_started, 0x02010100}, 1_000

    # While write_callback is sleeping 400ms, concurrent read and set_values must respond quickly
    t0 = System.monotonic_time(:millisecond)
    assert :ok = TcpServer.set_values(server, %{0x02020100 => 3.456, "02030000" => 0.789})
    assert {:ok, 3.456} = Master.read_data(reader, "000000000001", 0x02020100, timeout: 1_000)
    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed < 250

    assert :ok = Task.await(write_task, 2_000)
    assert {:ok, 231.5} = TcpServer.get_value(server, 0x02010100)
  end

  test "Slave.set_values/2 and TcpServer.set_values/2 atomically update multiple DIs" do
    {:ok, slave} =
      Slave.start_link(
        tty: "virtual:issue34_#{System.unique_integer([:positive])}",
        address: "000000000002"
      )

    on_exit(fn -> if Process.alive?(slave), do: Slave.stop(slave) end)

    assert %{status: :open, transport: :virtual} = Slave.state(slave)
    assert :ok = Slave.set_values(slave, [{0x02010100, 221.1}, {"02020100", 2.5}])
    assert {:ok, 221.1} = Slave.get_value(slave, 0x02010100)
    assert {:ok, 2.5} = Slave.get_value(slave, 0x02020100)

    {:ok, server} = TcpServer.start_link(port: 0, address: "000000000003")
    on_exit(fn -> if Process.alive?(server), do: TcpServer.stop(server) end)

    assert :ok = TcpServer.set_values(server, %{0x02010100 => 222.2, "02800002" => 50.05})
    assert {:ok, 222.2} = TcpServer.get_value(server, 0x02010100)
    assert {:ok, 50.05} = TcpServer.get_value(server, 0x02800002)
  end
end
