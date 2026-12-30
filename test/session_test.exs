defmodule SessionTest do
  use ExUnit.Case
  @fixture JSON.decode!(File.read!("fixtures/v1.json"))
  @hello @fixture["hello"]
  setup context do
    path =
      Path.join(
        System.tmp_dir!(),
        "actor-#{System.unique_integer([:positive])}-#{System.os_time()}"
      )

    on_exit(fn -> File.rm(path) end)
    # Keep the clock alive until the world has stopped processing ticks.
    time = start_supervised!({Agent, fn -> 0 end})
    clock = fn -> Agent.get(time, & &1) end

    e =
      Demo.load(path).entities["ship"]
      |> Map.put("motion", @fixture["motion"])
      |> Map.put("grounded", context[:grounded] || false)

    Demo.save(path, %{entities: %{"ship" => e}, damage: [], pending: []})
    opts = Demo.options(path, clock: clock, mono: clock, rate: context[:rate] || 1, port: 14141)
    start_supervised!({ActorSync, opts})
    %{time: time, path: path, opts: opts}
  end

  defp connect(n \\ 50) do
    case :gen_tcp.connect({127, 0, 0, 1}, 14141, [
           :binary,
           active: false,
           nodelay: true,
           packet: :line,
           buffer: 65536,
           packet_size: 65536
         ]) do
      {:ok, s} ->
        {s, ""}

      _ when n > 0 ->
        Process.sleep(10)
        connect(n - 1)
    end
  end

  defp read({s, _}, kind) do
    assert {:ok, line} = :gen_tcp.recv(s, 0, 1500)
    msg = JSON.decode!(line)
    assert msg["kind"] == kind, inspect(msg)
    msg
  end

  defp send_msg({s, session}, kind, data \\ %{}) do
    base = %{
      "id" => Integer.to_string(System.unique_integer([:positive])),
      "session" => session,
      "v" => 1,
      "world" => "demo",
      "kind" => kind
    }

    :ok = :gen_tcp.send(s, [JSON.encode!(Map.merge(base, data)), "\n"])
  end

  defp ready(hello \\ @hello) do
    c = connect()
    send_msg(c, "hello", hello)
    w = read(c, "welcome")
    a = {elem(c, 0), w["session"]}
    read(a, "begin")
    rows = for _ <- ActorSync.status(Demo.World).entities, do: read(a, "item")["entity"]
    send_msg(a, "ready", %{"ref" => read(a, "end")["id"]})
    sync(a)
    {a, rows}
  end

  defp sync(c) do
    send_msg(c, "ping")
    read(c, "pong")
  end

  defp grant(c, group \\ "flight") do
    send_msg(c, "acquire", %{"group" => group, "rev" => ActorSync.status(Demo.World).rev})
    read(c, "grant")
  end

  defp sample(g, seq),
    do:
      Map.take(g, ["group", "token", "bodies", "at"])
      |> Map.merge(%{"seq" => seq, "id" => "sample"})

  defp x(e), do: hd(e["motion"]["p"])
  defp ship, do: ActorSync.status(Demo.World).entities["ship"]

  test "T06 partition, coupled handoff, delayed writer and lost grant", %{time: t} do
    f = @fixture["partition"]
    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "tow"})
    {c, _} = ready()
    g = grant(c)
    assert map_size(g["bodies"]) == 2
    send_msg(c, "sample", sample(g, f["checkpoint"]))
    sync(c)
    :gen_tcp.close(elem(c, 0))
    Agent.update(t, fn _ -> f["expires"] end)
    assert x(ship()) == 150
    Agent.update(t, fn _ -> f["return"] end)
    {b, rows} = ready()
    assert Enum.all?(rows, &(x(&1) == f["expected_x"]))
    grant(b)
    send_msg(b, "sample", sample(g, f["stale"]))
    assert read(b, "error")["reason"] == f["reason"]
    Agent.update(t, fn _ -> 25000 end)
    assert x(ship()) == 350
  end

  test "restart invalidates token", %{opts: opts, time: t} do
    {c, _} = ready()
    g = grant(c)
    stop_supervised!(ActorSync)
    Agent.update(t, fn _ -> 3000 end)
    start_supervised!({ActorSync, opts})
    {b, [e]} = ready()
    assert x(e) == 130
    send_msg(b, "sample", sample(g, 2))
    assert read(b, "error")["reason"] == "invalid_grant"
  end

  test "T05 retry release then sixty seconds", %{time: t} do
    {c, _} = ready()
    g = grant(c)

    for _ <- 1..2 do
      send_msg(c, "release", sample(g, 1))
      read(c, "released")
    end

    Agent.update(t, fn _ -> 60000 end)
    {_, [e]} = ready()
    assert_in_delta x(e), 700, 0.01
  end

  test "T03 commands, mission, durable dedup after lost ack", %{path: p, time: t} do
    {c, _} = ready()
    g = grant(c)
    :ok = ActorSync.put(Demo.World, put_in(ship(), ["fields", "mission"], "tow"))
    assert read(c, "put")["entity"]["fields"]["mission"] == "tow"

    :ok =
      ActorSync.command(Demo.World, "cmd", "ship", "begin_capture", %{"target_id" => "t"}, 500)

    read(c, "command")
    send_msg(c, "receipt", %{"ref" => "cmd"})
    send_msg(c, "result", %{"ref" => "cmd", "result" => "done"})
    assert_receive {:command, "cmd", :received}, 1000
    assert_receive {:command, "cmd", "done"}, 1000
    assert ActorSync.outcome(Demo.World, "cmd") == {:ok, "done"}

    event = %{
      "id" => "event",
      "name" => "cable_snapped",
      "args" => %{"cable_id" => "c"},
      "token" => g["token"],
      "entity_id" => "ship",
      "at" => 0
    }

    send_msg(c, "event", event)
    for _ <- 1..100, Demo.load(p).damage == [], do: Process.sleep(2)
    assert Demo.load(p).damage == ["c"]
    :gen_tcp.close(elem(c, 0))
    Agent.update(t, fn _ -> 5001 end)
    {b, _} = ready()
    send_msg(b, "event", event)
    assert read(b, "committed")["result"] == "recorded"
    assert Demo.load(p).damage == ["c"]
  end

  test "T04 snapshot barrier, ordered mutations, refresh and tombstone" do
    c = connect()
    send_msg(c, "hello", @hello)
    a = {elem(c, 0), read(c, "welcome")["session"]}
    e = %{ship() | "entity_id" => "two"}
    :ok = ActorSync.put(Demo.World, e)
    :ok = ActorSync.put(Demo.World, e)
    :ok = ActorSync.delete(Demo.World, "two")
    assert {:error, :entity} = ActorSync.put(Demo.World, e)
    for k <- ["begin", "item", "end"], do: read(a, k)
    send_msg(a, "acquire", %{"group" => "flight", "rev" => ActorSync.status(Demo.World).rev})
    assert [1, 2, 3] == for(k <- ["put", "put", "delete"], do: read(a, k)["rev"])
    assert read(a, "error")["reason"] == "not_ready"
    send_msg(a, "refresh")
    assert read(a, "begin")["rev"] == 3
    assert read(a, "item")["entity"]["entity_id"] == "ship"
    read(a, "end")
  end

  @tag grounded: true
  test "T08 grounded", %{time: t} do
    Agent.update(t, fn _ -> 60000 end)
    {c, [e]} = ready()
    assert x(e) == 100
    send_msg(c, "acquire", %{"group" => "flight", "rev" => ActorSync.status(Demo.World).rev})
    assert read(c, "error")["reason"] == "unavailable"
  end

  @tag rate: 2
  test "T08 accelerated" do
    {c, _} = ready()
    send_msg(c, "acquire", %{"group" => "flight", "rev" => ActorSync.status(Demo.World).rev})
    assert read(c, "error")["reason"] == "not_ready"
  end

  test "T09 validation and T10 competing runtime" do
    {a, _} = ready()
    c = connect()

    for {changes, reason} <- [
          {%{"key" => "bad"}, "authentication"},
          {%{"world" => "wrong"}, "world"},
          {%{"v" => 2}, "version"},
          {%{}, "busy"}
        ] do
      send_msg(c, "hello", Map.merge(@hello, changes))
      assert read(c, "error")["reason"] == reason
    end

    g = grant(a)
    send_msg(a, "sample", put_in(sample(g, 1), ["bodies", "ship", "q"], [0, 0, 0, 0]))
    assert read(a, "error")["reason"] == "motion"
    send_msg(a, "put", %{"mission" => "x"})
    assert read(a, "error")["reason"] == "unsupported"
    assert ship()["fields"]["mission"] == "outbound"
  end

  test "a lost grant still expires with a responsive socket", %{time: t} do
    {c, _} = ready()
    grant(c)
    Agent.update(t, fn _ -> 4000 end)
    sync(c)
    Agent.update(t, fn _ -> 5000 end)
    assert ActorSync.status(Demo.World).owners["ship"] == :host
    {_, [e]} = ready()
    assert x(e) == 150
  end

  test "an entire motion group crosses the default TCP buffer" do
    e = ship()
    for i <- 1..32, do: :ok = ActorSync.put(Demo.World, %{e | "entity_id" => "other-#{i}"})
    {c, _} = ready()
    g = grant(c)
    assert byte_size(JSON.encode!(g)) > 4096
    assert map_size(g["bodies"]) == 33
    send_msg(c, "release", sample(g, 1))
    read(c, "released")
  end

  test "T01 process replacement updates a single identity" do
    {c, _} = ready()
    start_supervised!({Registry, keys: :unique, name: Demo.Registry})

    for name <- ["Kite", "Replacement"] do
      pid =
        spawn(fn ->
          Registry.register(Demo.Registry, "ship", nil)
          :ok = ActorSync.put(Demo.World, put_in(ship(), ["fields", "callsign"], name))

          receive do
            :stop -> :ok
          end
        end)

      ref = Process.monitor(pid)
      assert read(c, "put")["entity"]["fields"]["callsign"] == name
      assert [{^pid, _}] = Registry.lookup(Demo.Registry, "ship")
      send(pid, :stop)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      assert map_size(ActorSync.status(Demo.World).entities) == 1
    end
  end

  test "T07 moving frame, rotation and large offset" do
    f = @fixture["moving_origin"]
    assert (f["world_m"] - f["origin_m"]) * 100 == f["local_cm"]
    assert (f["world_mps"] - f["origin_mps"]) * 100 == f["local_cmps"]
    assert ActorSync.Motion.valid?(%{@fixture["motion"] | "q" => f["rotation"]})
    {c, _} = ready()
    g = grant(c)
    send_msg(c, "sample", put_in(sample(g, 1), ["bodies", "ship", "origin"], 2))
    assert read(c, "error")["reason"] == "motion"
    assert ActorSync.status(Demo.World).owners["ship"] == :physics
  end

  test "headless poses are opt-in and stop at the handoff", %{time: t} do
    c = connect()
    send_msg(c, "hello", Map.put(@hello, "poses", true))
    a = {elem(c, 0), read(c, "welcome")["session"]}
    read(a, "begin")
    read(a, "item")
    send_msg(a, "ready", %{"ref" => read(a, "end")["id"]})
    assert read(a, "poses")["bodies"]["ship"]["p"] == [100, 0, 0]
    Agent.update(t, fn _ -> 100 end)
    assert read(a, "poses")["bodies"]["ship"]["p"] == [101, 0, 0]
    grant(a)
    Agent.update(t, fn _ -> 300 end)
    Process.sleep(110)
    sync(a)
  end

  test "expired reports are held for reconciliation", %{time: t, path: path} do
    {c, _} = ready()
    g = grant(c)
    Agent.update(t, fn _ -> 6000 end)
    {b, _} = ready()

    send_msg(b, "event", %{
      "name" => "cable_snapped",
      "args" => %{"cable_id" => "c"},
      "token" => g["token"],
      "entity_id" => "ship",
      "at" => 20
    })

    assert read(b, "committed")["result"] == "pending_review"
    assert %{pending: [_], damage: []} = Demo.load(path)
  end

  test "snapshot interest and invisible changes", %{opts: opts} do
    stop_supervised!(ActorSync)

    start_supervised!(
      {ActorSync, Keyword.put(opts, :interest, fn e -> e["fields"]["mission"] == "outbound" end)}
    )

    {a, _} = ready()
    :ok = ActorSync.put(Demo.World, put_in(ship(), ["fields", "mission"], "hidden"))
    assert read(a, "leave")["entity_id"] == "ship"
    :ok = ActorSync.put(Demo.World, ship())
    assert read(a, "cursor")["rev"] == 2
    send_msg(a, "acquire", %{"group" => "flight", "rev" => ActorSync.status(Demo.World).rev})
    assert read(a, "error")["reason"] == "unavailable"
    :ok = ActorSync.put(Demo.World, put_in(ship(), ["fields", "mission"], "outbound"))
    assert read(a, "put")["rev"] == 3
  end

  defmodule ApprovingHost do
    defdelegate load(path), to: Demo
    defdelegate save(path, state), to: Demo
    defdelegate advance(e, t, reason), to: Demo

    def create(d, %{"type" => "vessel", "args" => args}) when args == %{} do
      {:ok, %{d.entities["ship"] | "entity_id" => "approved", "group" => "new"}}
    end

    def create(d, %{"type" => "vessel", "args" => %{"independent" => true}}) do
      {:ok, Map.delete(%{d.entities["ship"] | "entity_id" => "approved"}, "group")}
    end

    def create(_, _), do: :deny
  end

  test "B5 approval is optional and request IDs survive restart", %{opts: opts} do
    {c, _} = ready()
    request = %{"id" => "build", "type" => "vessel", "args" => %{}}
    send_msg(c, "create", request)
    assert read(c, "error")["reason"] == "creation_disabled"
    stop_supervised!(ActorSync)
    opts = Keyword.put(opts, :host, ApprovingHost)
    start_supervised!({ActorSync, opts})
    {a, _} = ready()
    send_msg(a, "create", request)
    assert read(a, "put")["entity"]["entity_id"] == "approved"
    assert read(a, "created")["entity_id"] == "approved"
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {b, rows} = ready()
    assert length(rows) == 2
    send_msg(b, "create", request)
    assert read(b, "created")["entity_id"] == "approved"
  end

  test "T10 reconnect before expiry and recovery after a final checkpoint", %{time: t} do
    {c, _} = ready()
    g = grant(c)
    send_msg(c, "sample", put_in(sample(g, 1), ["bodies", "ship", "p"], [350, 0, 0]))
    sync(c)
    :gen_tcp.close(elem(c, 0))
    Agent.update(t, fn _ -> 4900 end)
    b = connect()
    send_msg(b, "hello", @hello)
    assert read(b, "error")["reason"] == "busy"
    Agent.update(t, fn _ -> 5000 end)
    {_, [e]} = ready()
    assert x(e) == 400
  end

  @tag :resilience
  test "heartbeats alone cannot perpetuate a stalled writer after its first sample", %{time: t} do
    {a, _} = ready()
    g = grant(a)
    send_msg(a, "sample", sample(g, 1))
    sync(a)
    Agent.update(t, fn _ -> 4000 end)
    sync(a)
    Agent.update(t, fn _ -> 5000 end)
    assert ActorSync.status(Demo.World).owners["ship"] == :host
    assert x(ship()) == 150
  end

  @tag :resilience
  test "a replacement runtime cannot complete an earlier session's command", %{time: t} do
    {a, _} = ready()

    :ok =
      ActorSync.command(
        Demo.World,
        "order",
        "ship",
        "begin_capture",
        %{"target_id" => "tow"},
        10000
      )

    read(a, "command")
    Agent.update(t, fn _ -> 5000 end)
    {b, _} = ready()
    send_msg(b, "result", %{"ref" => "order", "result" => "done"})
    sync_result = read(b, "error")
    assert sync_result["reason"] == "unknown_command"
    assert_receive {:command, "order", :unknown}
    assert ActorSync.outcome(Demo.World, "order") == {:ok, :unknown}
  end

  @tag :resilience
  test "conflicting retries cannot consume another event acknowledgement", %{path: path} do
    {c, _} = ready()
    g = grant(c)

    e = %{
      "name" => "cable_snapped",
      "id" => "k",
      "args" => %{"cable_id" => "rope1"},
      "entity_id" => "ship",
      "token" => g["token"],
      "at" => 0
    }

    send_msg(c, "event", e)
    assert read(c, "committed")["result"] == "recorded"
    send_msg(c, "event", put_in(e, ["args", "cable_id"], "rope2"))
    assert read(c, "error")["reason"] == "id_conflict"
    assert Demo.load(path).damage == ["rope1"]
  end

  @tag :resilience
  test "conflicting final checkpoint cannot be acknowledged as a successful retry" do
    {c, _} = ready()
    g = grant(c)
    send_msg(c, "release", sample(g, 1))
    read(c, "released")
    send_msg(c, "release", put_in(sample(g, 1), ["bodies", "ship", "p"], [1, 0, 0]))
    assert read(c, "error")["reason"] == "id_conflict"
    assert x(ship()) == 100
  end

  @tag :resilience
  test "a stale baseline cannot acquire a group that changed during transfer" do
    {c, _} = ready()
    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "tow"})
    send_msg(c, "acquire", %{"group" => "flight", "rev" => 0})
    read(c, "put")
    assert read(c, "error")["reason"] == "stale_baseline"
    assert ActorSync.status(Demo.World).owners == %{"ship" => :host, "tow" => :host}
  end

  @tag :resilience
  test "late host publication cannot rewind a released checkpoint", %{time: t} do
    {a, [baseline]} = ready()
    g = grant(a)
    Agent.update(t, fn _ -> 1000 end)

    final =
      sample(g, 1)
      |> Map.put("at", 1000)
      |> put_in(["bodies", "ship", "at"], 1000)
      |> put_in(["bodies", "ship", "p"], [200, 0, 0])

    send_msg(a, "release", final)
    read(a, "released")

    assert {:error, :stale_motion} =
             ActorSync.put(Demo.World, put_in(baseline, ["fields", "mission"], "new"))

    assert x(ship()) == 200
  end

  test "repeated partitions with generated stale, malformed and reordered writes", %{time: t} do
    :rand.seed(:exsss, {91, 22, 130})

    Enum.reduce(1..20, nil, fn round, old ->
      start = (round - 1) * 10000
      Agent.update(t, fn _ -> start end)
      {c, [baseline]} = ready()
      assert x(baseline) == if(round == 1, do: 100, else: (round - 1) * 1000 + 139.6)
      g = grant(c)
      assert is_nil(old) or g["token"] != old

      Enum.reduce(1..40, {0, x(baseline)}, fn i, {seq, prev} ->
        at = start + i
        Agent.update(t, fn _ -> at end)
        pos = round * 1000 + i

        m =
          sample(g, seq + 1)
          |> Map.put("at", at)
          |> put_in(["bodies", "ship", "at"], at)
          |> put_in(["bodies", "ship", "p"], [pos, 0, 0])

        {packet, rejection} =
          case if(i == 40, do: 1, else: :rand.uniform(10)) do
            n when n <= 3 -> {m, nil}
            4 -> {Map.put(m, "seq", seq), "stale"}
            5 -> {Map.put(m, "token", old || "obsolete"), "invalid_grant"}
            6 -> {Map.put(m, "at", at + 251), "stale"}
            7 -> {Map.put(m, "bodies", %{}), "motion"}
            8 -> {put_in(m, ["bodies", "ship", "q"], [0, 1, 0, 1]), "motion"}
            9 -> {put_in(m, ["bodies", "ship", "p"], [1, 2, "bad"]), "motion"}
            10 -> {Map.put(m, "seq", 9_007_199_254_740_992), "stale"}
          end

        send_msg(c, "sample", packet)

        if rejection do
          assert read(c, "error")["reason"] == rejection
          assert x(ship()) == prev
          {seq, prev}
        else
          sync(c)
          assert x(ship()) == pos
          {seq + 1, pos}
        end
      end)

      :gen_tcp.close(elem(c, 0))
      g["token"]
    end)
  end

  test "a blocked writer is evicted and its durable revisions resynchronize", %{time: time} do
    {c, _} = ready()
    g = grant(c)
    send_msg(c, "sample", sample(g, 1))
    sync(c)
    pid = :sys.get_state(Demo.World).peer
    ref = Process.monitor(pid)
    true = :erlang.suspend_process(pid)

    try do
      for n <- 1..270 do
        :ok =
          ActorSync.put(Demo.World, put_in(ship(), ["fields", "callsign"], Integer.to_string(n)))
      end

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1500
    after
      if Process.alive?(pid), do: :erlang.resume_process(pid)
    end

    assert ActorSync.status(Demo.World).owners["ship"] == :physics
    Agent.update(time, fn _ -> 5000 end)
    {_, [e]} = ready()
    assert e["fields"]["callsign"] == "270"
    assert e["rev"] == 270
    assert x(e) == 150
  end

  @tag :teardown
  test "a socket closed before rearming exits normally and preserves the last event and lease",
       %{time: time, path: path} do
    {{socket, _} = c, _} = ready()
    g = grant(c)
    send_msg(c, "sample", put_in(sample(g, 1), ["bodies", "ship", "p"], [170, 0, 0]))
    sync(c)

    event = %{
      "id" => "last",
      "name" => "cable_snapped",
      "args" => %{"cable_id" => "rope"},
      "token" => g["token"],
      "entity_id" => "ship",
      "at" => 0
    }

    peer = :sys.get_state(Demo.World).peer
    ref = Process.monitor(peer)

    # Freeze the world until the peer is waiting for its final call. Close
    # both endpoints to force the invalid socket even on hosts that defer FIN
    # until the next active-once read.
    :ok = :sys.suspend(Demo.World)

    try do
      1 = :erlang.trace(peer, true, [:receive, :send])
      send_msg(c, "event", event)
      assert_receive {:trace, ^peer, :receive, {:tcp, accepted, _}}, 1500

      assert_receive {:trace, ^peer, :send, {:"$gen_call", _, {:wire, %{"id" => "last"}}}, _},
                     1500

      :ok = :gen_tcp.close(socket)
      :ok = :gen_tcp.close(accepted)
    after
      :ok = :sys.resume(Demo.World)
    end

    assert_receive {:DOWN, ^ref, :process, ^peer, reason}, 1500
    assert reason == :normal
    assert Demo.load(path).damage == ["rope"]
    Agent.update(time, fn _ -> 4999 end)
    assert ActorSync.status(Demo.World).owners["ship"] == :physics
    early = connect()
    send_msg(early, "hello", @hello)
    assert read(early, "error")["reason"] == "busy"
    :gen_tcp.close(elem(early, 0))

    Agent.update(time, fn _ -> 5000 end)
    {next, [row]} = ready()
    assert x(row) == 220
    refute grant(next)["token"] == g["token"]
    send_msg(next, "sample", sample(g, 2))
    assert read(next, "error")["reason"] == "invalid_grant"
    send_msg(next, "event", event)
    assert read(next, "committed")["result"] == "recorded"
    assert Demo.load(path).damage == ["rope"]
  end

  @tag :teardown
  test "repeated peer exits during eight active checkpoint streams leave the listener available",
       %{opts: opts, time: time} do
    stop_supervised!(ActorSync)

    schema = %{
      opts[:types]["vessel"]
      | fields: [
          {"name", :string, :elixir},
          {"reading", :double, :unreal_while_granted}
        ]
    }

    start_supervised!({ActorSync, put_in(opts, [:types, "sensor"], schema)})
    :ok = ActorSync.delete(Demo.World, "ship")
    ids = for i <- 1..8, do: "sensor-#{i}"

    for id <- ids do
      :ok =
        ActorSync.put(Demo.World, %{
          "entity_id" => id,
          "type" => "sensor",
          "motion" => @fixture["motion"],
          "fields" => %{"name" => id, "reading" => 0.0}
        })
    end

    hello = @hello |> put_in(["schemas", "sensor"], 1) |> Map.put("field_bindings", 1)

    for cycle <- 1..4 do
      {c, rows} = ready(hello)
      assert length(rows) == 8
      peer = :sys.get_state(Demo.World).peer
      ref = Process.monitor(peer)
      grants = for id <- ids, do: grant(c, id)
      assert ActorSync.status(Demo.World).active_groups == 8

      for seq <- 1..2 do
        for g <- grants do
          id = g["group"]
          props = %{id => %{"reading" => cycle * 1.0}}
          send_msg(c, "sample", Map.put(sample(g, seq), "properties", props))
        end

        # Confirm one full round, then close with more checkpoints in flight.
        if seq == 1, do: sync(c)
      end

      send_msg(c, "ping")
      :ok = :gen_tcp.close(elem(c, 0))
      assert_receive {:DOWN, ^ref, :process, ^peer, :normal}, 2000

      Agent.update(time, &(&1 + 5000))
      state = ActorSync.status(Demo.World)
      assert state.active_groups == 0 and state.rejections == 0

      for id <- ids do
        assert state.entities[id]["fields"] == %{"name" => id, "reading" => cycle * 1.0}
        assert x(state.entities[id]) == 100 + 50 * cycle
      end
    end
  end

  test "broken and oversize lines close only the originating connection" do
    {a, _} = ready()

    for line <- ["{oops}\n", <<255, 10>>, String.duplicate("x", 66000) <> "\n", "[]\n"] do
      {socket, _} = connect()
      :ok = :gen_tcp.send(socket, line)
      assert {:error, reason} = :gen_tcp.recv(socket, 0, 2000)
      assert reason in [:closed, :econnreset]
      sync(a)
    end
  end

  test "an unacknowledged irreversible command expires unknown and never replays", %{
    time: t,
    opts: opts
  } do
    {a, _} = ready()

    cmd = fn deadline ->
      ActorSync.command(
        Demo.World,
        "once",
        "ship",
        "begin_capture",
        %{"target_id" => "tow"},
        deadline
      )
    end

    assert :ok = cmd.(100)
    read(a, "command")
    Agent.update(t, fn _ -> 100 end)
    send_msg(a, "result", %{"ref" => "once", "result" => "late"})
    assert read(a, "error")["reason"] == "unknown_command"
    assert_receive {:command, "once", :unknown}
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {b, _} = ready()
    assert {:error, :duplicate_or_expired} = cmd.(200)
    assert ActorSync.outcome(Demo.World, "once") == {:ok, :unknown}
    sync(b)
  end

  test "a partial group release leaves every member under the same authority" do
    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "tow"})
    {a, _} = ready()
    g = grant(a)
    m = sample(g, 1) |> put_in(["bodies", "ship", "p"], [1000, 0, 0])
    send_msg(a, "release", update_in(m, ["bodies"], &Map.delete(&1, "tow")))
    assert read(a, "error")["reason"] == "motion"
    assert x(ship()) == 100
    assert ActorSync.status(Demo.World).owners == %{"ship" => :physics, "tow" => :physics}
    send_msg(a, "release", m)
    read(a, "released")
    assert ActorSync.status(Demo.World).owners == %{"ship" => :host, "tow" => :host}
    assert x(ship()) == 1000
  end

  test "reacquiring immediately after a clock-ahead release never rewinds simulation" do
    {a, _} = ready()
    g = grant(a)
    final = sample(g, 1) |> Map.put("at", 200) |> put_in(["bodies", "ship", "at"], 200)
    send_msg(a, "release", final)
    read(a, "released")
    next = grant(a)
    assert next["at"] == 200
    assert next["bodies"]["ship"]["at"] == next["at"]
    stale = sample(next, 1) |> Map.put("at", 0) |> put_in(["bodies", "ship", "at"], 0)
    send_msg(a, "sample", stale)
    assert read(a, "error")["reason"] == "stale"
  end

  test "a higher sequence does not make a lease-old pose fresh", %{time: t} do
    {a, _} = ready()
    g = grant(a)
    Agent.update(t, fn _ -> 3000 end)
    send_msg(a, "sample", sample(g, 1))
    sync(a)
    Agent.update(t, fn _ -> 5000 end)
    send_msg(a, "sample", sample(g, 2))
    assert read(a, "error")["reason"] == "stale"
  end

  test "a second launch on a busy port cannot overwrite a live grant", %{path: path, opts: opts} do
    {a, _} = ready()
    grant(a)
    before = File.read!(path)

    assert {:error, :eaddrinuse} =
             GenServer.start(ActorSync.World, Keyword.put(opts, :name, Demo.Second))

    assert File.read!(path) == before
    assert ActorSync.status(Demo.World).owners["ship"] == :physics
    sync(a)
  end

  @tag :reported
  test "ready session survives until the advertised twenty-second ping", %{opts: opts} do
    stop_supervised!(ActorSync)

    real =
      opts |> Keyword.drop([:clock, :mono]) |> Keyword.merge(heartbeat: 20_000, lease: 65_000)

    start_supervised!({ActorSync, real})
    {c, _} = ready()
    assert {:error, :timeout} = :gen_tcp.recv(elem(c, 0), 0, 20_000)
    sync(c)
  end

  @tag :reported
  test "delivery requires a checkpoint under this grant", %{time: t, path: path} do
    Agent.update(t, fn _ -> 6000 end)
    {c, _} = ready()
    g = grant(c)
    assert x(ship()) == 160

    event = %{
      "entity_id" => "ship",
      "name" => "cargo_arrived",
      "args" => %{"shipment_id" => "shipment-1"},
      "token" => g["token"],
      "at" => 6000
    }

    send_msg(c, "event", Map.put(event, "id", "early"))
    assert read(c, "committed")["result"] == "denied"
    assert Map.get(Demo.load(path), :deliveries, []) == []
    send_msg(c, "sample", sample(g, 1))
    send_msg(c, "event", Map.put(event, "id", "late"))
    assert read(c, "committed")["result"] == "delivered"
    assert Demo.load(path).deliveries == ["shipment-1"]
  end

  @tag reported: true, rate: 4
  test "4x advances motion while the lease runs at real speed", %{time: t} do
    {c, _} = ready()
    Agent.update(t, fn _ -> 1000 end)
    assert x(ship()) == 140
    assert ship()["motion"]["at"] == 4000
    Agent.update(t, fn _ -> 2000 end)
    sync(c)
    send_msg(c, "acquire", %{"group" => "flight", "rev" => 0})
    assert read(c, "error")["reason"] == "not_ready"
  end

  @tag :timeline
  test "stored simulation time survives edits, downtime and restarts at 4x and pause", %{
    opts: opts,
    time: clock,
    path: path
  } do
    initial = 1_800_000_000_000
    original = put_in(ship(), ["motion", "at"], initial)
    stop_supervised!(ActorSync)

    for rate <- [4, 0] do
      Agent.update(clock, fn _ -> initial end)
      Demo.save(path, %{entities: %{"ship" => original}, damage: [], pending: []})
      config = Keyword.put(opts, :rate, rate)
      start_supervised!({ActorSync, config})
      Agent.update(clock, &(&1 + 60_000))
      :ok = ActorSync.put_fields(Demo.World, "ship", %{"mission" => "return"})
      before = ship()
      assert x(before) == 100 + rate * 600
      assert before["motion"]["at"] == initial + rate * 60_000
      assert ActorSync.status(Demo.World).at == before["motion"]["at"]
      stop_supervised!(ActorSync)
      start_supervised!({ActorSync, config})
      assert ship() == before
      stop_supervised!(ActorSync)
      Agent.update(clock, &(&1 + 10_000))
      start_supervised!({ActorSync, config})
      assert x(ship()) == 100 + rate * 700
      assert ship()["motion"]["at"] == initial + rate * 70_000
      stop_supervised!(ActorSync)
    end
  end

  @tag :timeline
  @tag rate: 4
  test "rate changes require explicit continuity and 1x preserves the offset", %{
    opts: opts,
    time: clock,
    path: path
  } do
    Agent.update(clock, fn _ -> 1_000 end)
    assert x(ship()) == 140
    stop_supervised!(ActorSync)
    before = File.read!(path)
    paused = Keyword.put(opts, :rate, 0)
    assert {:error, reason} = start_supervised({ActorSync, paused})
    assert inspect(reason) =~ "rate_mismatch"
    assert File.read!(path) == before

    start_supervised!({ActorSync, Keyword.put(paused, :rate_change, :continue)})
    Agent.update(clock, &(&1 + 50_000))
    assert ship()["motion"]["at"] == 4_000
    assert x(ship()) == 140
    stop_supervised!(ActorSync)

    normal = Keyword.merge(opts, rate: 1, rate_change: :continue)
    start_supervised!({ActorSync, normal})
    assert x(ship()) == 140
    Agent.update(clock, &(&1 + 1_000))
    assert x(ship()) == 150
    {c, _} = ready()
    assert grant(c)["at"] == 5_000
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, Keyword.delete(normal, :rate_change)})
    assert ship()["motion"]["at"] == 5_000
    assert x(ship()) == 150
  end

  @tank_hello Map.merge(@hello, %{
                "field_bindings" => 1,
                "schemas" => %{"vessel" => 1, "fuel_tank" => 1}
              })
  defp add_tank(opts, tank \\ Demo.Tank.new(@fixture["motion"])) do
    stop_supervised!(ActorSync)
    opts = Demo.with_tank(opts)
    start_supervised!({ActorSync, opts})
    :ok = ActorSync.put(Demo.World, tank)
    opts
  end

  defp acquire_tank(c) do
    send_msg(c, "acquire", %{"group" => "valve-1", "rev" => ActorSync.status(Demo.World).rev})
    read(c, "grant")
  end

  defp valve_sample(g, seq, value) do
    Map.put(sample(g, seq), "properties", %{"tank-1" => %{"valve_actual_open" => value}})
  end

  @mounted_hello Map.put(@tank_hello, "attached_fields", 1)

  defp tank_v2(opts) do
    update_in(opts, [:types, "fuel_tank"], fn old ->
      %{old | version: 2, fields: [{"temperature", :double, :elixir} | old.fields]}
    end)
  end

  @tag :upgrade
  test "offline migration is atomic and preserves mounted records and event deduplication",
       %{opts: opts, path: path} do
    v1 = add_tank(opts, Demo.Tank.mounted("ship"))
    :ok = ActorSync.put(Demo.World, %{Demo.Tank.mounted("ship") | "entity_id" => "tank-2"})
    :ok = ActorSync.put_fields(Demo.World, "tank-2", %{"fuel_liters" => 0})
    {c, _} = ready(@mounted_hello)
    g = grant(c)

    event = %{
      "id" => "snap",
      "entity_id" => "ship",
      "name" => "cable_snapped",
      "at" => g["at"],
      "token" => g["token"],
      "args" => %{"cable_id" => "c"}
    }

    send_msg(c, "event", event)
    assert read(c, "committed")["result"] == "recorded"
    v2 = tank_v2(v1)
    assert {:error, :world_running} = ActorSync.migrate(v2, %{}, :commit)
    assert {:error, :outstanding_grants} = ActorSync.migrate(v2, %{})
    send_msg(c, "release", Map.put(sample(g, 1), "properties", g["properties"]))
    read(c, "released")
    stop_supervised!(ActorSync)
    original = File.read!(path)
    before = Demo.load(path)
    assert {:error, _} = start_supervised({ActorSync, v2})

    assert {:error,
            {:migration, [{"tank-1", {:missing_step, 1}}, {"tank-2", {:missing_step, 1}}]}} =
             ActorSync.migrate(v2, %{})

    fail = fn
      "tank-1", f -> {:ok, Map.put(f, "temperature", 0)}
      "tank-2", _ -> raise "private failure"
    end

    key = {"fuel_tank", 1}

    assert {:error, {:migration, [{"tank-2", {:failed_step, 1}}]}} =
             ActorSync.migrate(v2, %{key => fail}, :commit)

    assert {:error, {:invalid_store, _, :schema_or_fields}} =
             ActorSync.migrate(v2, %{key => {:defaults, %{"temperature" => "bad"}}}, :commit)

    steps = %{
      key => {:defaults, %{"temperature" => 21, "fuel_liters" => 55, "valve_actual_open" => true}}
    }

    assert {:ok, %{mode: :dry_run, changed: 2}} = ActorSync.migrate(v2, steps)
    assert File.read!(path) == original
    assert {:ok, %{mode: :commit, changed: 2}} = ActorSync.migrate(v2, steps, :commit)
    migrated = Demo.load(path)
    assert Map.delete(migrated, :entities) == Map.delete(before, :entities)
    assert migrated.entities["ship"] == before.entities["ship"]

    for id <- ["tank-1", "tank-2"] do
      old = before.entities[id]

      assert migrated.entities[id] == %{
               old
               | "fields" => Map.put(old["fields"], "temperature", 21),
                 "schema" => 2
             }
    end

    assert {:ok, %{changed: 0}} = ActorSync.migrate(v2, steps, :commit)

    assert {:error, {:migration, [{_, :downgrade}, {_, :downgrade}]}} =
             ActorSync.migrate(v1, steps, :commit)

    for _ <- 1..2 do
      start_supervised!({ActorSync, v2})
      {next, rows} = ready(put_in(@mounted_hello, ["schemas", "fuel_tank"], 2))
      assert Map.new(rows, &{&1["entity_id"], &1}) == migrated.entities
      send_msg(next, "event", event)
      assert read(next, "committed")["result"] == "recorded"
      assert Demo.load(path).damage == ["c"]
      stop_supervised!(ActorSync)
    end
  end

  @tag :upgrade
  test "version steps chain without skipping an intermediate conversion", %{
    opts: opts,
    path: path
  } do
    v3 = add_tank(opts) |> tank_v2() |> put_in([:types, "fuel_tank", :version], 3)
    stop_supervised!(ActorSync)
    steps = %{{"fuel_tank", 1} => {:defaults, %{"temperature" => 20}}}
    assert {:error, {:migration, [{"tank-1", {:missing_step, 2}}]}} = ActorSync.migrate(v3, steps)
    convert = fn _, f -> {:ok, Map.update!(f, "temperature", &(&1 + 273.15))} end

    assert {:ok, %{changed: 1}} =
             ActorSync.migrate(v3, Map.put(steps, {"fuel_tank", 2}, convert), :commit)

    assert Demo.load(path).entities["tank-1"]["fields"]["temperature"] == 293.15
  end

  @tag :upgrade
  test "old client only sees its negotiated fields and cannot overwrite migrated values",
       %{opts: opts, path: path} do
    v1 = add_tank(opts)
    stop_supervised!(ActorSync)
    v2 = Keyword.put(tank_v2(v1), :compatible_types, Map.take(v1[:types], ["fuel_tank"]))
    steps = %{{"fuel_tank", 1} => {:defaults, %{"temperature" => 20}}}
    assert {:ok, %{changed: 1}} = ActorSync.migrate(v2, steps, :commit)
    start_supervised!({ActorSync, v2})
    raw = connect()
    send_msg(raw, "hello", @tank_hello)
    w = read(raw, "welcome")
    assert w["schemas"] == @tank_hello["schemas"]
    assert w["field_bindings"] == ActorSync.Fields.manifest(ActorSync.Fields.prepare(v1[:types]))
    c = {elem(raw, 0), w["session"]}
    rows = regroup_snapshot(c, 1)
    assert rows["tank-1"]["schema"] == 1
    refute Map.has_key?(rows["tank-1"]["fields"], "temperature")
    g = acquire_tank(c)
    :ok = ActorSync.put_fields(Demo.World, "tank-1", %{"temperature" => 25, "fuel_liters" => 70})
    put = read(c, "put")["entity"]
    assert put["schema"] == 1 and put["fields"]["fuel_liters"] == 70
    refute Map.has_key?(put["fields"], "temperature")
    sample = valve_sample(g, 1, true)
    send_msg(c, "sample", put_in(sample, ["properties", "tank-1", "temperature"], 10))
    assert read(c, "error")["reason"] == "invalid_properties"
    send_msg(c, "sample", Map.delete(sample, "properties"))
    assert read(c, "error")["reason"] == "invalid_properties"
    send_msg(c, "sample", sample)
    sync(c)
    stored = Demo.load(path).entities["tank-1"]
    assert stored["schema"] == 2 and stored["fields"]["temperature"] == 25
    assert stored["fields"]["valve_actual_open"]
    :gen_tcp.close(elem(c, 0))
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, v2})
    {b, rows} = ready(put_in(@tank_hello, ["schemas", "fuel_tank"], 2))
    assert stored in rows
    new = acquire_tank(b)
    assert new["properties"]["tank-1"]["valve_actual_open"]
    send_msg(b, "sample", valve_sample(g, 999, false))
    assert read(b, "error")["reason"] == "invalid_grant"
    assert Demo.load(path).entities["tank-1"] == stored
  end

  @tag :upgrade
  test "missing or incompatible prior contracts are refused before granting", %{opts: opts} do
    stop_supervised!(ActorSync)
    old = Demo.Tank.schema()
    opts = opts |> Demo.with_tank() |> tank_v2()

    for prior <- [
          nil,
          %{old | fields: [{"fuel_liters", :integer, :elixir} | tl(old.fields)]},
          %{old | fields: [{"fuel_liters", :double, :unreal_while_granted} | tl(old.fields)]},
          %{old | fields: Enum.drop(old.fields, -1)},
          %{old | commands: %{"extra" => %{}}},
          Map.put(old, :semantics, %{"fuel_liters" => "gallons"})
        ] do
      rules = if prior, do: %{"fuel_tank" => prior}, else: %{}
      start_supervised!({ActorSync, Keyword.put(opts, :compatible_types, rules)})
      c = connect()
      send_msg(c, "hello", @tank_hello)

      assert %{
               "reason" => "schema",
               "type" => "fuel_tank",
               "host_version" => 2,
               "client_version" => 1
             } = read(c, "error")

      refute ActorSync.status(Demo.World).connected
      stop_supervised!(ActorSync)
    end
  end

  @tag :regroup
  test "adapter defaults are resolved before interest checks and saved on load", %{
    opts: opts,
    path: path
  } do
    stop_supervised!(ActorSync)
    data = Demo.load(path)
    Demo.save(path, update_in(data, [:entities, "ship"], &Map.delete(&1, "group")))
    interest = fn e -> e["group"] == e["entity_id"] end
    start_supervised!({ActorSync, Keyword.merge(opts, host: ApprovingHost, interest: interest)})
    assert Demo.load(path).entities["ship"]["group"] == "ship"
    {c, [row]} = ready()
    assert row["group"] == "ship"
    send_msg(c, "create", %{"type" => "vessel", "args" => %{"independent" => true}})
    assert read(c, "put")["entity"]["group"] == "approved"
    assert read(c, "created")["entity_id"] == "approved"
  end

  @tag :regroup
  test "disconnect retains the regroup lock until expiry, then both children move offline", %{
    time: time,
    opts: opts,
    path: path
  } do
    add_tank(opts, Demo.Tank.mounted("ship"))
    :ok = ActorSync.put(Demo.World, %{Demo.Tank.mounted("ship") | "entity_id" => "tank-2"})
    {c, _} = ready(@mounted_hello)
    grant(c)
    :gen_tcp.close(elem(c, 0))
    for _ <- 1..100, ActorSync.status(Demo.World).connected, do: Process.sleep(5)
    refute ActorSync.status(Demo.World).connected
    assert {:error, :busy} = ActorSync.regroup(Demo.World, "ship", "ship")
    Agent.update(time, fn _ -> 5000 end)
    :ok = ActorSync.regroup(Demo.World, "ship", "ship")
    saved = Demo.load(path)
    assert map_size(saved.entities) == 3

    assert Enum.all?(saved.entities, fn {_, e} ->
             e["rev"] == saved.rev and e["group"] == "ship"
           end)

    assert x(saved.entities["ship"]) == 150
    {next, _} = ready(@mounted_hello)
    g = grant(next, "ship")
    assert Map.keys(g["bodies"]) == ["ship"]
    assert Enum.sort(Map.keys(g["properties"])) == ["tank-1", "tank-2"]
  end

  @tag :regroup
  test "omitted body groups default only on creation and persist across edits", %{path: path} do
    body = Map.delete(ship(), "group")
    :ok = ActorSync.put(Demo.World, body)
    assert ship()["group"] == "flight"
    :ok = ActorSync.put(Demo.World, %{body | "entity_id" => "skiff"})
    assert Demo.load(path).entities["skiff"]["group"] == "skiff"
    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "escort"})
    assert Demo.load(path).entities["escort"]["group"] == "flight"

    for bad <- [nil, "", 10, <<255>>, String.duplicate("x", 129)] do
      assert {:error, :entity} = ActorSync.put(Demo.World, Map.put(body, "group", bad))
      assert {:error, :group} = ActorSync.regroup(Demo.World, "ship", bad)
    end

    assert {:error, :identity} = ActorSync.put(Demo.World, Map.put(body, "group", "skiff"))
    assert {:error, :entity} = ActorSync.regroup(Demo.World, "missing", "flight")
    assert :ok = ActorSync.regroup(Demo.World, "ship", "flight")
    assert Demo.load(path).rev == 3
  end

  defp regroup_snapshot(c, rev) do
    assert %{"rev" => ^rev, "count" => count} = read(c, "begin")
    rows = for _ <- 1..count, do: read(c, "item")["entity"]
    assert %{"rev" => ^rev, "id" => tag} = read(c, "end")
    send_msg(c, "ready", %{"ref" => tag})
    Map.new(rows, &{&1["entity_id"], &1})
  end

  @tag :regroup
  test "two independent bodies join and split with their mounted fields and distinct motion",
       %{opts: opts, time: time, path: path} do
    body = Map.delete(ship(), "group")
    :ok = ActorSync.delete(Demo.World, "ship")
    skiff = %{body | "entity_id" => "skiff"}
    carrier = put_in(%{body | "entity_id" => "carrier"}, ["motion", "v"], [-2, 0, 0])
    :ok = ActorSync.put(Demo.World, skiff)
    :ok = ActorSync.put(Demo.World, carrier)
    opts = add_tank(opts, Demo.Tank.mounted("skiff"))
    assert {:error, :entity} = ActorSync.regroup(Demo.World, "tank-1", "carrier")
    {c, items} = ready(@mounted_hello)
    rows = Map.new(items, &{&1["entity_id"], &1})
    assert rows == Demo.load(path).entities
    assert rows["skiff"]["group"] == rows["tank-1"]["group"]
    assert rows["carrier"]["group"] == "carrier"

    a = grant(c, "skiff")
    assert Map.keys(a["bodies"]) == ["skiff"]
    assert a["properties"]["tank-1"] == %{"valve_actual_open" => false}
    join = fn -> ActorSync.regroup(Demo.World, "skiff", "carrier") end
    assert {:error, :busy} = join.()
    b = grant(c, "carrier")
    assert Map.keys(b["bodies"]) == ["carrier"]
    assert b["properties"] == %{}
    before = Demo.load(path)
    assert map_size(before.grants) == 2
    assert {:error, :busy} = join.()
    assert Demo.load(path) == before

    send_msg(
      c,
      "release",
      put_in(valve_sample(a, 1, true), ["bodies", "skiff", "p"], [150, 0, 0])
    )

    read(c, "released")
    before = Demo.load(path)
    assert {:error, :busy} = join.()
    assert Demo.load(path) == before
    send_msg(c, "release", sample(b, 1))
    read(c, "released")

    Agent.update(time, fn _ -> 1000 end)
    :ok = join.()
    joined = regroup_snapshot(c, before.rev + 1)
    assert map_size(joined) == 3
    assert Enum.all?(joined, fn {_, e} -> e["group"] == "carrier" end)
    assert joined["skiff"]["rev"] == joined["tank-1"]["rev"]
    assert joined["tank-1"]["parent_id"] == "skiff"
    assert joined["tank-1"]["fields"]["valve_actual_open"]
    refute Map.has_key?(joined["tank-1"], "motion")
    assert x(joined["skiff"]) == 160 and x(joined["carrier"]) == 98
    edit = joined["skiff"] |> Map.delete("group") |> put_in(["fields", "mission"], "towing")
    :ok = ActorSync.put(Demo.World, edit)
    assert read(c, "put")["entity"]["group"] == "carrier"
    tow = grant(c, "carrier")
    assert Enum.sort(Map.keys(tow["bodies"])) == ["carrier", "skiff"]
    assert tow["properties"] == %{"tank-1" => %{"valve_actual_open" => true}}
    assert ActorSync.status(Demo.World).active_groups == 1
    assert {:error, :busy} = ActorSync.regroup(Demo.World, "skiff", "skiff")
    send_msg(c, "sample", sample(b, 99))
    assert read(c, "error")["reason"] == "invalid_grant"
    send_msg(c, "release", valve_sample(tow, 1, true))
    read(c, "released")

    Agent.update(time, fn _ -> 2000 end)
    :ok = ActorSync.regroup(Demo.World, "skiff", "skiff")
    split = regroup_snapshot(c, before.rev + 3)
    assert split["tank-1"]["group"] == "skiff"
    assert split["tank-1"]["parent_id"] == "skiff"
    assert split["skiff"]["fields"]["mission"] == "towing"
    assert x(split["skiff"]) == 170 and x(split["carrier"]) == 96

    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {next, items} = ready(@mounted_hello)
    assert Map.new(items, &{&1["entity_id"], &1}) == split
    assert grant(next, "skiff")["properties"] == tow["properties"]
    assert grant(next, "carrier")["properties"] == %{}
    assert ActorSync.status(Demo.World).active_groups == 2

    for old <- [a, b, tow] do
      send_msg(next, "sample", sample(old, 999))
      assert read(next, "error")["reason"] == "invalid_grant"
    end

    assert ActorSync.status(Demo.World).entities == split
  end

  @tag :regroup
  test "regroup snapshots supersede pending baselines without dropping unrelated grants" do
    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "other", "group" => "other"})
    {c, _} = ready()
    other = grant(c, "other")
    :ok = ActorSync.regroup(Demo.World, "ship", "first")
    :ok = ActorSync.regroup(Demo.World, "ship", "second")
    send_msg(c, "acquire", %{"group" => "flight", "rev" => 1})
    assert regroup_snapshot(c, 2)["ship"]["group"] == "first"
    send_msg(c, "acquire", %{"group" => "second", "rev" => 3})
    assert regroup_snapshot(c, 3)["ship"]["group"] == "second"
    assert read(c, "error")["reason"] == "stale_baseline"
    assert read(c, "error")["reason"] == "not_ready"
    send_msg(c, "sample", sample(other, 1))
    sync(c)
    assert ActorSync.status(Demo.World).ready
    assert grant(c, "second")["bodies"]["ship"]
    assert ActorSync.status(Demo.World).active_groups == 2
  end

  @tag :mounted
  test "child checkpoints share the parent token and cannot add a body or overwrite host fields",
       %{opts: opts, path: path} do
    opts = add_tank(opts, Demo.Tank.mounted("ship"))
    old = connect()
    send_msg(old, "hello", @tank_hello)
    assert read(old, "error")["reason"] == "attached_fields_required"
    {c, rows} = ready(@mounted_hello)
    assert [child] = Enum.filter(rows, &(&1["parent_id"] == "ship"))
    assert child["group"] == "flight" and not Map.has_key?(child, "motion")
    g = grant(c)
    assert Map.keys(g["bodies"]) == ["ship"]
    assert g["properties"] == %{"tank-1" => %{"valve_actual_open" => false}}
    s = ActorSync.status(Demo.World)
    assert s.owners == %{"ship" => :physics, "tank-1" => :attached}
    assert s.field_owners["tank-1"]["valve_actual_open"] == :unreal
    assert {:error, :field_authority} = Demo.Tank.close_valve(Demo.World)
    :ok = ActorSync.put_fields(Demo.World, "tank-1", %{"fuel_liters" => 60})
    assert read(c, "put")["entity"]["fields"]["fuel_liters"] == 60
    msg = put_in(valve_sample(g, 1, true), ["bodies", "ship", "p"], [160, 0, 0])
    send_msg(c, "sample", put_in(msg, ["bodies", "tank-1"], g["bodies"]["ship"]))
    assert read(c, "error")["reason"] == "motion"
    send_msg(c, "sample", put_in(msg, ["properties", "tank-1", "fuel_liters"], 100))
    assert read(c, "error")["reason"] == "invalid_properties"
    send_msg(c, "sample", Map.delete(msg, "properties"))
    assert read(c, "error")["reason"] == "invalid_properties"
    assert x(ship()) == 100
    send_msg(c, "sample", msg)
    sync(c)
    assert x(ship()) == 160
    assert Demo.load(path).entities["tank-1"]["fields"]["valve_actual_open"]
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {b, rows} = ready(@mounted_hello)
    assert Enum.sort(Enum.map(rows, & &1["entity_id"])) == ["ship", "tank-1"]
    next = grant(b)
    assert next["properties"]["tank-1"]["valve_actual_open"]
    send_msg(b, "sample", valve_sample(g, 99, false))
    assert read(b, "error")["reason"] == "invalid_grant"
    send_msg(b, "release", valve_sample(next, 1, false))
    read(b, "released")
    tank = ActorSync.status(Demo.World).entities["tank-1"]
    refute tank["fields"]["valve_actual_open"]
    refute Map.has_key?(tank, "motion")
  end

  @tag :mounted
  test "reparenting preserves the child and requires two idle groups", %{opts: opts} do
    add_tank(opts, Demo.Tank.mounted("ship"))
    assert {:error, :has_children} = ActorSync.delete(Demo.World, "ship")

    for bad <- [
          Demo.Tank.mounted("missing"),
          Demo.Tank.mounted("tank-1"),
          Map.put(Demo.Tank.mounted("ship"), "group", "other"),
          Map.put(Demo.Tank.mounted("ship"), "motion", @fixture["motion"])
        ] do
      assert {:error, :invalid_parent} = ActorSync.put(Demo.World, bad)
    end

    :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => "other", "group" => "second"})
    {c, _} = ready(@mounted_hello)
    g = grant(c)
    assert {:error, :busy} = ActorSync.reparent(Demo.World, "tank-1", "other")
    send_msg(c, "release", valve_sample(g, 1, true))
    read(c, "released")
    :ok = ActorSync.reparent(Demo.World, "tank-1", "other")
    moved = read(c, "put")["entity"]
    assert moved["entity_id"] == "tank-1" and moved["group"] == "second"
    assert moved["parent_id"] == "other" and moved["fields"]["valve_actual_open"]
    assert grant(c)["properties"] == %{}
    assert {:error, :busy} = ActorSync.reparent(Demo.World, "tank-1", "ship")
    send_msg(c, "acquire", %{"group" => "second", "rev" => ActorSync.status(Demo.World).rev})
    next = read(c, "grant")
    assert Map.keys(next["bodies"]) == ["other"]
    assert next["properties"]["tank-1"]["valve_actual_open"]
  end

  @tag :mounted
  test "pose batches omit children and a lease expiry restores child writes", %{
    opts: opts,
    time: t
  } do
    add_tank(opts, Demo.Tank.mounted("ship"))
    {c, _} = ready(Map.put(@mounted_hello, "poses", true))
    assert Map.keys(read(c, "poses")["bodies"]) == ["ship"]
    g = grant(c)
    send_msg(c, "sample", valve_sample(g, 1, true))
    sync(c)
    Agent.update(t, fn _ -> 5000 end)
    :ok = Demo.Tank.close_valve(Demo.World)
    assert x(ship()) == 150
    {b, _} = ready(@mounted_hello)
    refute grant(b)["properties"]["tank-1"]["valve_actual_open"]
  end

  @tag :bindings
  test "Elixir edits a delegated valve immediately on disconnect, before motion fallback", %{
    opts: opts,
    time: t,
    path: path
  } do
    add_tank(opts)
    {a, _} = ready(@tank_hello)
    g = acquire_tank(a)
    assert g["properties"]["tank-1"]["valve_actual_open"] == false
    assert ActorSync.status(Demo.World).field_owners["tank-1"]["valve_actual_open"] == :unreal
    send_msg(a, "sample", valve_sample(g, 1, true))
    sync(a)
    assert Demo.load(path).entities["tank-1"]["fields"]["valve_actual_open"]
    assert {:error, :field_authority} = Demo.Tank.close_valve(Demo.World)

    assert {:error, :field_authority} =
             ActorSync.put_fields(Demo.World, "tank-1", %{
               "fuel_liters" => 0,
               "valve_actual_open" => false
             })

    assert :ok = ActorSync.put_fields(Demo.World, "tank-1", %{"fuel_liters" => 60.0})
    assert read(a, "put")["entity"]["fields"]["fuel_liters"] == 60
    peer = :sys.get_state(Demo.World).peer
    ref = Process.monitor(peer)
    :gen_tcp.close(elem(a, 0))
    assert_receive {:DOWN, ^ref, :process, ^peer, _}, 1000
    for _ <- 1..100, ActorSync.status(Demo.World).connected, do: Process.sleep(1)
    state = ActorSync.status(Demo.World)
    assert state.owners["tank-1"] == :physics
    assert state.field_owners["tank-1"]["valve_actual_open"] == :elixir
    :ok = Demo.Tank.close_valve(Demo.World)
    :ok = ActorSync.put_fields(Demo.World, "tank-1", %{"fuel_liters" => 45.0})
    assert Demo.load(path).entities["tank-1"]["fields"]["valve_actual_open"] == false
    Agent.update(t, fn _ -> 6000 end)
    {b, rows} = ready(@tank_hello)
    assert [tank] = Enum.filter(rows, &(&1["entity_id"] == "tank-1"))

    assert tank["fields"] == %{
             "fuel_liters" => 45.0,
             "valve_actual_open" => false,
             "valve_requested_open" => false
           }

    next = acquire_tank(b)
    assert next["properties"]["tank-1"]["valve_actual_open"] == false
    send_msg(b, "sample", valve_sample(g, 500, true))
    assert read(b, "error")["reason"] == "invalid_grant"
    assert ActorSync.status(Demo.World).entities["tank-1"]["fields"]["valve_actual_open"] == false
    send_msg(b, "release", valve_sample(next, 1, true))
    read(b, "released")
    assert :ok = Demo.Tank.close_valve(Demo.World)
    assert read(b, "put")["entity"]["fields"]["valve_actual_open"] == false
  end

  @tag :bindings
  test "a silent partition, restart and malformed valve writes preserve authority", %{
    opts: opts,
    time: t
  } do
    opts = add_tank(opts)
    c = connect()
    send_msg(c, "hello", Map.delete(@tank_hello, "field_bindings"))
    assert read(c, "error")["reason"] == "field_bindings_required"
    {a, _} = ready(@tank_hello)
    g = acquire_tank(a)

    for patch <- [
          %{"fuel_liters" => 1, "valve_actual_open" => true},
          %{"valve_actual_open" => "yes"},
          %{}
        ] do
      send_msg(a, "sample", Map.put(sample(g, 1), "properties", %{"tank-1" => patch}))
      assert read(a, "error")["reason"] == "invalid_properties"
    end

    assert ActorSync.status(Demo.World).entities["tank-1"]["fields"]["fuel_liters"] == 80
    send_msg(a, "sample", valve_sample(g, 1, true))
    sync(a)
    tank = ActorSync.status(Demo.World).entities["tank-1"]

    assert {:error, :field_authority} =
             ActorSync.put(Demo.World, put_in(tank, ["fields", "valve_actual_open"], false))

    Agent.update(t, fn _ -> 4999 end)
    assert {:error, :field_authority} = Demo.Tank.close_valve(Demo.World)
    Agent.update(t, fn _ -> 5000 end)
    :ok = Demo.Tank.close_valve(Demo.World)
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {b, _} = ready(@tank_hello)
    assert acquire_tank(b)["properties"]["tank-1"]["valve_actual_open"] == false
  end

  @tag :bindings
  test "refill is a host decision with a durable result and one published edit", %{
    opts: opts,
    path: path
  } do
    opts = add_tank(opts)
    {c, _} = ready(@tank_hello)
    g = acquire_tank(c)

    event = %{
      "id" => "fill",
      "entity_id" => "tank-1",
      "name" => "request_refill",
      "at" => g["at"],
      "token" => g["token"],
      "args" => %{"liters" => 10}
    }

    send_msg(c, "event", %{event | "id" => "premature"})
    assert read(c, "committed")["result"] == "denied"
    send_msg(c, "sample", valve_sample(g, 1, false))
    send_msg(c, "event", put_in(event, ["args", "fuel_liters"], 100))
    assert read(c, "error")["reason"] == "invalid_event"
    send_msg(c, "event", event)
    put = read(c, "put")
    assert put["entity"]["fields"]["fuel_liters"] == 90
    assert read(c, "committed")["result"] == "refilled"
    assert {_, "refilled"} = Demo.load(path).reports["fill"]
    send_msg(c, "event", event)
    assert read(c, "committed")["result"] == "refilled"
    send_msg(c, "event", put_in(event, ["args", "liters"], 5))
    assert read(c, "error")["reason"] == "id_conflict"

    for amount <- [-10, 0, 11] do
      send_msg(c, "event", %{event | "id" => "fill-#{amount}", "args" => %{"liters" => amount}})
      assert read(c, "committed")["result"] == "denied"
    end

    send_msg(c, "sample", valve_sample(g, 2, true))
    send_msg(c, "event", %{event | "id" => "open"})
    assert read(c, "committed")["result"] == "denied"
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    {b, _} = ready(@tank_hello)
    send_msg(b, "event", event)
    assert read(b, "committed")["result"] == "refilled"
    send_msg(b, "event", %{event | "id" => "late"})
    assert read(b, "committed")["result"] == "pending_review"
    assert ActorSync.status(Demo.World).rev == put["rev"]
    assert ActorSync.status(Demo.World).entities["tank-1"]["fields"]["fuel_liters"] == 90
  end

  @tag :bindings
  test "explicit schema validation names bad declarations" do
    for bad <- [
          %{"valve" => :boolean},
          [{"valve", :boolean}],
          [{"valve", :boolean, nil}],
          [{"valve", :boolean, :elixir}, {"valve", :boolean, :unreal_while_granted}]
        ] do
      assert_raise ArgumentError, ~r/fuel_tank.*valve/, fn ->
        ActorSync.Fields.prepare(%{"fuel_tank" => %{fields: bad}})
      end
    end
  end

  # Keep the visible world at one ship and grow only the negotiated catalog.
  defp registry(opts, count, padding) do
    base = opts[:types]

    {types, 0} =
      Enum.map_reduce(1..count, padding, fn i, remaining ->
        {fields, rest} =
          Enum.map_reduce(1..16, remaining, fn j, room ->
            n = min(100, room)
            {{"parameter_#{j}" <> String.duplicate("x", n), :double, :elixir}, room - n}
          end)

        {{"part_#{i}", %{base["vessel"] | fields: fields}}, rest}
      end)

    Keyword.put(opts, :types, Map.merge(base, Map.new(types)))
  end

  defp welcome_size(opts) do
    start_supervised!({ActorSync, opts})
    c = connect()
    ref = :binary.copy(<<0>>, 128)
    schemas = Map.new(opts[:types], fn {k, v} -> {k, v.version} end)

    send_msg(
      c,
      "hello",
      Map.merge(@tank_hello, %{"schemas" => schemas, "id" => ref, "poses" => false})
    )

    assert {:ok, line} = :gen_tcp.recv(elem(c, 0), 0, 1500)
    assert %{"kind" => "welcome", "ref" => ^ref, "max_line" => 65536} = JSON.decode!(line)
    assert read(c, "begin")["count"] == 1
    assert read(c, "item")["entity"]["entity_id"] == "ship"
    read(c, "end")
    :gen_tcp.close(elem(c, 0))
    stop_supervised!(ActorSync)
    byte_size(line)
  end

  @tag :capacity
  test "reject only excess groups, reuse a release and expire a stalled writer", %{
    opts: opts,
    time: clock
  } do
    assert ActorSync.Listener.max_groups(100, 1000) == 40
    assert ActorSync.Listener.max_groups(200, 1000) == 80
    assert ActorSync.Listener.max_groups(1, 1000) == 0
    # Use a fast interval to exercise the transition with a small fixture.
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, Keyword.put(opts, :interval, 10)})

    for i <- 1..4 do
      id = "actor-#{i}"
      :ok = ActorSync.put(Demo.World, %{ship() | "entity_id" => id, "group" => id})
    end

    {c, _} = ready()
    state = ActorSync.status(Demo.World)
    assert state.max_groups == 4
    acquire = fn group -> send_msg(c, "acquire", %{"group" => group, "rev" => state.rev}) end

    grants =
      for group <- ["flight", "actor-1", "actor-2", "actor-3"] do
        acquire.(group)
        read(c, "grant")
      end

    acquire.("actor-4")

    assert %{"reason" => "capacity", "group" => "actor-4", "max_groups" => 4, "interval" => 10} =
             read(c, "error")

    for g <- grants, do: send_msg(c, "sample", sample(g, 1))
    sync(c)
    full = ActorSync.status(Demo.World)
    assert full.session == state.session and full.active_groups == 4
    assert full.owners["actor-4"] == :host
    assert {:message_queue_len, n} = full.queue
    assert n < 32
    [released | healthy] = grants
    send_msg(c, "release", sample(released, 2))
    read(c, "released")
    acquire.("actor-4")
    added = read(c, "grant")
    Agent.update(clock, fn _ -> 4000 end)

    for g <- healthy do
      send_msg(c, "sample", sample(g, 2))
    end

    sync(c)
    assert ActorSync.status(Demo.World).session == state.session
    assert added["group"] == "actor-4"
    # Heartbeats and the other groups cannot renew the stalled group.
    Agent.update(clock, fn _ -> 5000 end)
    expired = ActorSync.status(Demo.World)
    refute expired.connected
    assert expired.active_groups == 0
  end

  @tag :catalog
  test "welcome preflight includes versions, escaped ref, envelope and LF", %{
    opts: opts,
    time: t,
    path: path
  } do
    stop_supervised!(ActorSync)
    Agent.update(t, fn _ -> 9_007_199_254_740_991 end)
    padding = 65_536 - welcome_size(registry(opts, 75, 0))
    assert padding > 0
    assert welcome_size(registry(opts, 75, padding)) == 65_536
    before = File.read!(path)

    for {count, pad} <- [{75, padding + 1}, {80, 0}] do
      assert {:error, reason} = start_supervised({ActorSync, registry(opts, count, pad)})
      error = inspect(reason)
      assert error =~ "welcome_too_large"
      assert error =~ "limit: 65536"
      if count == 75, do: assert(error =~ "bytes: 65537")
      assert File.read!(path) == before
    end

    assert welcome_size(registry(opts, 50, 0)) < 65_536
  end
end
