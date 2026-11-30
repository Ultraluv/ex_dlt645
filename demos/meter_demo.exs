# End-to-end DL/T 645-2007 virtual electric meter + master + telemetry demo.
# Run with: mix run demos/meter_demo.exs

alias ExDlt645.{Master, Slave, VirtualBus}

# Attach a simple Telemetry handler to observe request RTT
:telemetry.attach(
  "dlt645-demo-logger",
  [:ex_dlt645, :request, :stop],
  fn _event, %{duration: duration}, meta, _config ->
    us = System.convert_time_unit(duration, :native, :microsecond)
    IO.puts("[Telemetry] func=0x#{Integer.to_string(meta.func || 0, 16)} addr=#{meta.address} result=#{meta.result} rtt=#{us}µs")
  end,
  nil
)

bus = :demo_virtual_bus
{:ok, _bus} = VirtualBus.start_link(name: bus)

meter_addr = "202600000001"

{:ok, slave} =
  Slave.start_link(
    address: meter_addr,
    tty: "virtual",
    uart_opts: [virtual_bus: bus],
    data: %{
      0x00010000 => 4567.89,
      0x02010100 => 221.5,
      0x02020100 => 12.345,
      0x02030000 => 2.7344,
      0x02800002 => 50.01
    }
  )

{:ok, master} =
  Master.start_link(
    tty: "virtual",
    uart_opts: [virtual_bus: bus],
    timeout: 2_000
  )

IO.puts("=== DL/T 645-2007 Demo ===")
{:ok, discovered_addr} = ExDlt645.read_address(master)
IO.puts("Discovered Meter Address: #{discovered_addr}")

{:ok, energy} = ExDlt645.read_data(master, meter_addr, 0x00010000)
{:ok, scaled_energy} = ExDlt645.read_data(master, meter_addr, 0x00010000, multiplier: 20)
{:ok, voltage} = ExDlt645.read_data(master, meter_addr, 0x02010100)
{:ok, current} = ExDlt645.read_data(master, meter_addr, 0x02020100)
{:ok, power} = ExDlt645.read_data(master, meter_addr, 0x02030000)
{:ok, freq} = ExDlt645.read_data(master, meter_addr, 0x02800002)

IO.puts("Forward Active Energy : #{energy} kWh (with 20x CT: #{scaled_energy} kWh)")
IO.puts("Phase A Voltage       : #{voltage} V")
IO.puts("Phase A Current       : #{current} A")
IO.puts("Active Power          : #{power} kW")
IO.puts("Grid Frequency        : #{freq} Hz")

Master.stop(master)
Slave.stop(slave)
