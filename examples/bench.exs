Code.require_file("demo.exs", __DIR__)

defmodule Bench do
  def load(n) do
    e = Demo.load("/tmp/unused-actor-benchmark-#{System.os_time()}").entities["ship"]

    %{
      entities:
        Map.new(1..n, fn i ->
          {to_string(i),
           %{e | "entity_id" => to_string(i), "group" => to_string(div(i - 1, 100))}}
        end)
    }
  end

  defdelegate advance(e, t, r), to: Demo
  def save(_, _), do: :ok

  def read(s, k) do
    {:ok, line} = :gen_tcp.recv(s, 0, 5000)
    %{"kind" => ^k} = JSON.decode!(line)
  end

  def write(s, k, data) do
    msg =
      Map.merge(
        %{
          "v" => 1,
          "world" => "demo",
          "id" => to_string(System.unique_integer([:positive])),
          "kind" => k,
          "session" => Process.get(:sid, "")
        },
        data
      )

    :ok = :gen_tcp.send(s, [JSON.encode!(msg), "\n"])
  end

  def ms, do: System.monotonic_time(:millisecond)

  def run(n, seconds) do
    caller = self()
    port = String.to_integer(System.get_env("BENCH_PORT", to_string(15000 + n)))

    {:ok, _} =
      ActorSync.start_link(
        Demo.options(n,
          host: Bench,
          port: port,
          observe: fn
            :sample_age, t -> send(caller, {:age, t})
            _, _ -> :ok
          end
        )
      )

    Process.sleep(200)
    t = ms()

    {:ok, s} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [
        :binary,
        packet: :line,
        buffer: 65536,
        packet_size: 65536,
        active: false,
        nodelay: true
      ])

    write(s, "hello", JSON.decode!(File.read!("fixtures/v1.json"))["hello"])
    Process.put(:sid, read(s, "welcome")["session"])
    read(s, "begin")
    for _ <- 1..n, do: read(s, "item")
    baseline = read(s, "end")
    write(s, "ready", %{"ref" => baseline["id"]})
    first = ms() - t

    gs =
      for i <- 0..(div(n, 100) - 1) do
        write(s, "acquire", %{"group" => to_string(i), "rev" => baseline["rev"]})
        read(s, "grant")
      end

    start = ms()

    stats =
      for i <- 1..(seconds * 10) do
        Process.sleep(max(0, start + i * 100 - ms()))

        if rem(i, 10) == 0 do
          write(s, "ping", %{})
          read(s, "pong")
        end

        at = System.system_time(:millisecond)

        for g <- gs do
          b =
            Map.new(g["bodies"], fn {id, m} ->
              {id, %{m | "at" => at, "p" => [hd(m["p"]) + (at - m["at"]) / 100, 0, 0]}}
            end)

          write(s, "sample", %{
            "at" => at,
            "seq" => i,
            "group" => g["group"],
            "token" => g["token"],
            "bodies" => b
          })
        end

        for _ <- gs do
          receive do
            {:age, a} -> a
          after
            3000 -> raise "missing sample"
          end
        end
        |> then(fn ages ->
          {ages, :erlang.memory(:total),
           elem(Process.info(Process.whereis(Demo.World), :message_queue_len), 1)}
        end)
      end

    elapsed = ms() - start
    {:ok, bytes} = :inet.getstat(s, [:send_oct, :recv_oct])
    :gen_tcp.close(s)
    Process.sleep(5200)
    e = ActorSync.status(Demo.World).entities["1"]["motion"]
    g = hd(gs)
    error = abs(hd(e["p"]) - hd(g["bodies"]["1"]["p"]) - (e["at"] - g["at"]) / 100)
    ages = Enum.sort(Enum.flat_map(stats, &elem(&1, 0)))

    IO.inspect(%{
      actors: n,
      elapsed_ms: elapsed,
      bytes: bytes,
      snapshot_ms: first,
      age_p50: Enum.at(ages, div(length(ages), 2)),
      age_p95: Enum.at(ages, div(length(ages) * 95, 100)),
      max_vm_bytes: Enum.max(Enum.map(stats, &elem(&1, 1))),
      queue: Enum.max(Enum.map(stats, &elem(&1, 2))),
      recovery_error_m: error
    })
  end
end

[n, seconds] = System.argv()
Bench.run(String.to_integer(n), String.to_integer(seconds))
