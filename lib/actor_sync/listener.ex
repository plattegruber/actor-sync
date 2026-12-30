defmodule ActorSync.Listener do
  use GenServer
  require Logger
  @max_line 65_536
  @messages_per_second 500
  def max_line, do: @max_line

  # All groups may send on the same frame. Reserve traffic for pings,
  # acquisitions, commands and events, and bound a burst to half the queue.
  def max_groups(interval, heartbeat) do
    samples = min(400, max(0, @messages_per_second - 90 - ceil(1000 / heartbeat)))
    min(128, div(samples, ceil(1000 / interval)))
  end

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  def listen(port),
    do:
      :gen_tcp.listen(port, [
        :binary,
        ip: {127, 0, 0, 1},
        packet: :line,
        buffer: @max_line,
        packet_size: @max_line,
        active: false,
        reuseaddr: true,
        nodelay: true,
        send_timeout: 1000,
        send_timeout_close: true
      ])

  def init({name, tasks}) do
    listener = GenServer.call(name, :listener)
    {:ok, {listener, name, tasks}, {:continue, :accept}}
  end

  def handle_continue(:accept, {listener, name, tasks}), do: accept(listener, name, tasks)

  defp accept(listener, name, tasks) do
    {:ok, socket} = :gen_tcp.accept(listener)

    case Task.Supervisor.start_child(tasks, fn ->
           receive do
             :start -> loop(socket, name, System.monotonic_time(:millisecond), 0)
           after
             2000 -> :ok
           end
         end) do
      {:ok, pid} ->
        case :gen_tcp.controlling_process(socket, pid) do
          :ok -> send(pid, :start)
          _ -> :gen_tcp.close(socket)
        end

      _ ->
        :gen_tcp.close(socket)
    end

    accept(listener, name, tasks)
  end

  # Only unauthenticated connections need a local timeout. The world
  # enforces the negotiated session lease once it starts the snapshot.
  defp loop(socket, name, start, count, timeout \\ 15_000) do
    # The socket may have closed while the world was committing a message.
    # OTP's inet driver reports :einval for a port that is already gone.
    case :inet.setopts(socket, active: :once) do
      :ok ->
        receive_packet(socket, name, start, count, timeout)

      {:error, reason}
      when reason in [:closed, :einval, :enotconn, :econnreset, :econnaborted, :ebadf] ->
        :ok

      {:error, reason} ->
        Logger.warning("ActorSync failed to rearm TCP socket: #{inspect(reason)}")
    end
  end

  # Only an incoming TCP packet consumes active: :once. Outbound sends
  # leave the existing read armed.
  defp receive_packet(socket, name, start, count, timeout) do
    receive do
      {:tcp, ^socket, line} ->
        now = System.monotonic_time(:millisecond)
        {start, count} = if now - start >= 1000, do: {now, 0}, else: {start, count}

        with true <- count < @messages_per_second,
             {:ok, msg} when is_map(msg) <- JSON.decode(line),
             :ok <- GenServer.call(name, {:wire, msg}) do
          loop(socket, name, start, count + 1, timeout)
        else
          _ -> :gen_tcp.close(socket)
        end

      {:snapshot, base, entities} ->
        Enum.each(entities, fn e ->
          packet = [
            JSON.encode_to_iodata!(
              Map.merge(base, %{
                "entity" => e,
                "id" => Integer.to_string(System.unique_integer([:positive]))
              })
            ),
            "\n"
          ]

          if IO.iodata_length(packet) > @max_line or :gen_tcp.send(socket, packet) != :ok,
            do: exit(:normal)
        end)

        receive_packet(socket, name, start, count, :infinity)

      {:write, packet} ->
        if IO.iodata_length(packet) <= @max_line and :gen_tcp.send(socket, packet) == :ok,
          do: receive_packet(socket, name, start, count, timeout)

      _ ->
        :ok
    after
      timeout -> :ok
    end
  end
end
