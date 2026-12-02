defmodule ExDlt645.TcpDisconnectTest do
  use ExUnit.Case, async: true

  alias ExDlt645.Master
  alias ExDlt645.Transport.Tcp

  test "peer closure completes a pending passive read" do
    {:ok, listener} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    {:ok, transport} = Tcp.start_link()
    :ok = Tcp.open(transport, "tcp://127.0.0.1", port: port)
    {:ok, peer} = :gen_tcp.accept(listener)
    reader = Task.async(fn -> Tcp.read(transport, 5_000) end)
    assert wait_for_reader(transport, 100)
    :ok = :gen_tcp.close(peer)
    assert Task.yield(reader, 500) == {:ok, {:error, :closed}}
    :ok = :gen_tcp.close(listener)
    :ok = Tcp.stop(transport)
  end

  test "master records peer closure and finishes the affected request" do
    {:ok, listener} = :gen_tcp.listen(0, active: false, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    id = make_ref()
    receiver = self()

    events = [
      [:ex_dlt645, :request, :stop],
      [:ex_dlt645, :link, :lifecycle],
      [:ex_dlt645, :transport, :read_interrupted]
    ]

    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward/4, receiver)
    on_exit(fn -> :telemetry.detach(id) end)

    master =
      start_supervised!(
        {Master, [tty: "tcp://127.0.0.1", uart_opts: [port: port], master_id: id]}
      )

    transport = Master.state(master).uart_pid
    {:ok, peer} = :gen_tcp.accept(listener)
    pending = Task.async(fn -> Master.read_data(master, "123456789012", 0x02010100) end)
    assert {:ok, _} = :gen_tcp.recv(peer, 0, 500)
    assert wait_for_reader(transport, 100)
    :ok = :gen_tcp.close(peer)
    assert {:ok, {:error, :closed}} = Task.yield(pending, 500)

    assert_receive {[:ex_dlt645, :transport, :read_interrupted], %{count: 1},
                    %{owner_pid: ^master, trigger: :peer_closed, reason: :closed}}

    assert_receive {[:ex_dlt645, :request, :stop], _,
                    %{master_id: ^id, stage: :transport_read, reason: :closed}}

    assert_receive {[:ex_dlt645, :link, :lifecycle], _,
                    %{master_id: ^id, trigger: :peer_closed, reason: :closed}}

    assert Master.state(master).status == :closed
    assert :ok = Master.open(master)
    {:ok, second_peer} = :gen_tcp.accept(listener)
    assert Master.state(master).status == :open
    :ok = :gen_tcp.close(second_peer)
    :ok = :gen_tcp.close(listener)
  end

  def forward(event, measurements, metadata, pid), do: send(pid, {event, measurements, metadata})

  defp wait_for_reader(_transport, 0), do: false

  defp wait_for_reader(transport, attempts) do
    if :sys.get_state(transport).waiting_reader do
      true
    else
      Process.sleep(5)
      wait_for_reader(transport, attempts - 1)
    end
  end
end
