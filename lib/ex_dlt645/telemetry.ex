defmodule ExDlt645.Telemetry do
  @moduledoc """
  DL/T 645 telemetry events. All event names below are prefixed with `[:ex_dlt645]`
  and all duration measurements use the system's native time unit.

  | Suffix | Measurements and metadata |
  | --- | --- |
  | `[:request, :start]` | `system_time` and request identifiers, operation, address, function, DI and `timeout_ms`. |
  | `[:request, :stop]` | `duration`, `monotonic_time`, and available queue, flush, write and reply wait durations and byte counts. Metadata adds `result`, `reason`, `stage`, and `outcome`. |
  | `[:request, :matching]` | Counts of skipped frames by first mismatch (direction, address, function or DI), decode errors, and bytes returned by the transport read. Includes the request ID. |
  | `[:link, :lifecycle]` | Count and duration of open, reopen, close, and asynchronous link errors. Metadata adds role, transport, trigger and result. |
  | `[:transport, :read_interrupted]` | Count of pending TCP readers released by a close, reopen, or socket error. Metadata identifies the transport and owner. |
  | `[:frame, :decode]` | Count and frame size, with a decode status and value kind. A meter exception includes its error code. |
  | `[:framer, :discard]` | Nonzero scanner counters per input chunk, partial-frame timeout, or receive flush. Scanner failures count rejected candidates during resynchronization. |
  | `[:slave, :service]` | Count and duration, with service result, exception code and reply write result. |
  | `[:wire, :summary]` | Optional master byte counts and direction, enabled with `:frame_summary`. Entries describe transport writes and read chunks. |
  | `[:virtual_bus, :broadcast]` | Optional counts of bytes, endpoints and recipients, enabled with `VirtualBus.start_link(telemetry: true)`. |

  Start and stop use the same `request_id`, including closed and busy rejections.
  Broadcast success retains `result: :ok` and has `outcome: :broadcast_written`.
  Reply wait duration measures time spent obtaining an outcome after the write.
  Byte counts reflect the transport boundary, which can return framed data on UART.
  Identifiers such as request IDs, addresses and DIs are diagnostic metadata.
  These events omit frame payloads, decoded values, and write credentials.
  """

  @doc false
  def emit(event, measurements, metadata) do
    :telemetry.execute([:ex_dlt645 | event], measurements, metadata)
  end

  @doc false
  def transport_type(ExDlt645.Transport.Virtual), do: :virtual
  def transport_type(ExDlt645.Transport.Tcp), do: :tcp
  def transport_type(ExDlt645.Transport.UART), do: :uart
  def transport_type(_), do: :custom

  @doc false
  @spec start(map()) :: integer()
  def start(metadata) do
    started = System.monotonic_time()

    :telemetry.execute(
      [:ex_dlt645, :request, :start],
      %{system_time: System.system_time(:native)},
      metadata
    )

    started
  end

  @doc false
  @spec stop(map(), integer(), term(), map()) :: :ok
  def stop(metadata, started_at, result, measurements \\ %{}) do
    now = System.monotonic_time()
    {status, reason} = normalize(result)

    metadata =
      metadata
      |> Map.put(:result, status)
      |> Map.put(:reason, reason)

    :telemetry.execute(
      [:ex_dlt645, :request, :stop],
      Map.merge(measurements, %{duration: now - started_at, monotonic_time: now}),
      metadata
    )
  end

  @doc false
  @spec request_metadata(
          atom(),
          :master | :slave,
          :passive | :active,
          String.t(),
          byte() | nil,
          non_neg_integer() | nil
        ) :: map()
  def request_metadata(transport, role, mode, address, func, di) do
    %{
      transport: transport,
      role: role,
      mode: mode,
      address: address,
      func: func,
      di: di
    }
  end

  defp normalize(:ok), do: {:ok, nil}
  defp normalize({:ok, _}), do: {:ok, nil}
  defp normalize({:error, reason}), do: {:error, reason}
  defp normalize(other), do: {:error, other}

  @doc false
  def normalize_context(context) when is_map(context) do
    for {key, value} <- context,
        is_atom(key) or is_binary(key),
        is_binary(value) or is_atom(value) or is_number(value),
        into: %{} do
      {key, value}
    end
  end

  def normalize_context(context) when is_list(context) do
    if Keyword.keyword?(context) do
      context |> Map.new() |> normalize_context()
    else
      %{}
    end
  end

  def normalize_context(_), do: %{}

  @doc "Enables or disables raw frame telemetry for this library at runtime (default: false)."
  def set_raw_frame(enabled) when is_boolean(enabled) do
    :persistent_term.put({__MODULE__, :raw_frame}, enabled)
  end

  @doc "Enables raw frame telemetry while the given local capture process is alive."
  def set_raw_frame_owner(owner) when is_pid(owner) and node(owner) == node() do
    :persistent_term.put({__MODULE__, :raw_frame_owner}, owner)
  end

  def set_raw_frame_owner(nil) do
    :persistent_term.erase({__MODULE__, :raw_frame_owner})
    :ok
  end

  @doc false
  def raw_frame_enabled? do
    :persistent_term.get({__MODULE__, :raw_frame}, false) or
      case :persistent_term.get({__MODULE__, :raw_frame_owner}, nil) do
        nil -> false
        pid -> Process.alive?(pid)
      end
  end

  @doc false
  def raw_frame(direction, transport, bytes, context) do
    if raw_frame_enabled?() do
      redacted? = not public_frame?(bytes)

      measurements = %{byte_size: byte_size(bytes)}

      metadata = %{
        direction: direction,
        transport: transport,
        bytes: if(redacted?, do: :redacted, else: bytes),
        redacted?: redacted?,
        summary: nil
      }

      emit([:raw_frame], measurements, Map.merge(context, metadata))
    end

    :ok
  end

  # Unknown functions and commands that can carry credentials are redacted.
  defp public_frame?(<<0xFE, rest::binary>>), do: public_frame?(rest)

  defp public_frame?(
         <<0x68, _address::48, 0x68, _flags::3, function::5, length, _data::binary-size(length),
           _checksum, 0x16>>
       ) do
    function in [0x08, 0x11, 0x12, 0x13]
  end

  defp public_frame?(_), do: false
end
