Code.require_file("../examples/entities.exs", __DIR__)

defmodule ActorSync.EntityTest do
  use ExUnit.Case
  alias Demo.{Dredger, Flight, Winch, World}
  @motion JSON.decode!(File.read!("fixtures/v1.json"))["motion"]

  defmodule Door do
    import ActorSync.Entity, only: [entity: 3]
    @version 3
    entity "door",
      version: @version,
      binding: :placed_only,
      commands: %{"knock" => %{}},
      events: %{"locked" => %{}} do
      synced :room, :string, authority: :elixir, wire: "room_name"
      synced :open?, :boolean, wire: "is_open", authority: :unreal_while_granted, default: false
    end

    def new(id, room), do: %__MODULE__{id: id, room: room}
    def closed?(%__MODULE__{open?: open}), do: not open
  end

  defmodule OldDoor do
    import ActorSync.Entity, only: [entity: 3]

    entity "door", version: 3, binding: :placed_only do
      synced :room, :string, authority: :elixir
    end
  end

  defmodule RenamedDoor do
    import ActorSync.Entity, only: [entity: 3]

    entity "door", version: 3, binding: :placed_only do
      synced :sensor, :boolean, wire: "is_open", authority: :unreal_while_granted, default: true
      synced :label, :string, wire: "room_name", authority: :elixir
    end
  end

  defmodule WrongWriter do
    import ActorSync.Entity, only: [entity: 3]

    entity "door", version: 3, binding: :placed_only do
      synced :room, :string, wire: "room_name", authority: :elixir
      synced :open?, :boolean, wire: "is_open", authority: :elixir, default: false
    end
  end

  defmodule UpgradedDoor do
    import ActorSync.Entity, only: [entity: 3]

    entity "door", version: 4, binding: :placed_only do
      synced :room, :string, wire: "room_name", authority: :elixir
      synced :open?, :boolean, wire: "is_open", authority: :unreal_while_granted, default: false
      synced :locked, :boolean, authority: :elixir, default: true
    end
  end

  defmodule ReadProbe do
    defdelegate load(path), to: Demo.Flight
    defdelegate save(path, state), to: Demo.Flight

    # Advancing any other entity during fetch would fail this test.
    def advance(%{"entity_id" => "watched"} = e, at, :read),
      do: put_in(e, ["fields", "room_name"], "at #{at}")
  end

  setup do
    path = Path.join(System.tmp_dir!(), "entity-#{System.system_time(:nanosecond)}")
    on_exit(fn -> File.rm(path) end)
    opts = Flight.options(path, 17293)
    registry = Map.merge(opts[:types], ActorSync.Entity.types([Door]))
    opts = Keyword.merge(opts, types: registry, clock: fn -> 0 end)
    start_supervised!({ActorSync, opts})
    %{opts: opts}
  end

  test "ordinary Elixir construction, pattern matching, required keys and explicit contract" do
    assert_raise ArgumentError, fn -> struct!(Door, id: "door1") end
    door = Door.new("door1", "Atrium")
    assert Door.closed?(door)

    assert Door.schema() == %{
             version: 3,
             binding: :placed_only,
             events: %{"locked" => %{}},
             commands: %{"knock" => %{}},
             fields: [
               {"room_name", :string, :elixir},
               {"is_open", :boolean, :unreal_while_granted}
             ]
           }

    assert_raise ArgumentError, fn -> ActorSync.Entity.types([Door, OldDoor]) end
  end

  test "separate instances, create-once, patch without replaying an old sensor value" do
    door = Door.new("a", "West")
    assert :ok = Door.create(World, door, motion: @motion)
    assert :ok = Door.create(World, Door.new("b", "East"), motion: @motion)
    assert {:error, :already_exists} = Door.create(World, Door.new("a", "New"), motion: @motion)
    assert {:ok, ^door} = Door.fetch(World, "a")
    :ok = ActorSync.put_fields(World, "a", %{"is_open" => true})
    :ok = Door.put_fields(World, "a", room: "North")
    assert {:ok, %Door{room: "North", open?: true}} = Door.fetch(World, "a")
    assert {:ok, %Door{room: "East", open?: false}} = Door.fetch(World, "b")
    assert ActorSync.status(World).entities["a"]["group"] == "a"
    assert {:error, :schema} = OldDoor.fetch(World, "a")
    assert {:error, :schema} = OldDoor.put_fields(World, "a", room: "Wrong")
    assert {:error, :identity} = Winch.fetch(World, "a")
    assert {:error, :identity} = Winch.put_fields(World, "a", line_m: 4.0)
    assert {:error, :entity} = Door.fetch(World, "missing")
  end

  test "unknown, duplicate, empty or invalid edits leave the entire entity unchanged" do
    door = Door.new("a", "West")
    assert {:error, :placement} = Door.create(World, door, motion: @motion, parent_id: "x")
    :ok = Door.create(World, door, motion: @motion)
    rev = ActorSync.status(World).rev
    assert {:error, :unknown_field} = Door.put_fields(World, "a", room: "New", colour: 0)
    assert {:error, :unknown_field} = Door.put_fields(World, "a", %{"room_name" => "New"})
    assert {:error, :values} = Door.put_fields(World, "a", room: "New", open?: 1)
    assert {:error, :values} = Door.put_fields(World, "a", [])
    assert {:error, :duplicate_field} = Door.put_fields(World, "a", room: "x", room: "y")
    assert {:ok, ^door} = Door.fetch(World, "a")
    assert ActorSync.status(World).rev == rev
  end

  test "fetch advances just the selected host row without writing a snapshot", %{opts: opts} do
    :ok = Door.create(World, Door.new("other", "East"), motion: @motion)
    :ok = Door.create(World, Door.new("watched", "West"), motion: @motion)
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, Keyword.merge(opts, host: ReadProbe, clock: fn -> 321 end)})
    before = File.read!(opts[:store])
    assert {:ok, %Door{id: "watched", room: "at 321"}} = Door.fetch(World, "watched")
    assert File.read!(opts[:store]) == before
  end

  test "local names, order and defaults can change but stale writers cannot create or edit" do
    :ok = Door.create(World, Door.new("a", "West"), motion: @motion)
    assert {:ok, %RenamedDoor{label: "West", sensor: false}} = RenamedDoor.fetch(World, "a")
    :ok = RenamedDoor.put_fields(World, "a", label: "East")
    assert {:error, :schema} = WrongWriter.put_fields(World, "a", open?: true)
    assert {:error, :schema} = WrongWriter.fetch(World, "a")

    assert {:error, :schema} =
             WrongWriter.create(World, %WrongWriter{id: "b", room: "West"}, motion: @motion)

    assert {:error, :identity} = Door.create(World, %Winch{id: "b"}, motion: @motion)
    assert {:ok, %Door{room: "East", open?: false}} = Door.fetch(World, "a")
    assert {:error, :entity} = Door.fetch(World, "b")
  end

  test "new struct defaults cannot migrate an existing record", %{opts: opts} do
    :ok = Door.create(World, Door.new("a", "West"), motion: @motion)
    stop_supervised!(ActorSync)
    opts = put_in(opts, [:types, "door"], UpgradedDoor.schema())

    assert {:error, {:migration, [{"a", {:missing_step, 3}}]}} =
             ActorSync.migrate(opts, %{}, :commit)

    assert {:error, _} = start_supervised({ActorSync, opts})
    steps = %{{"door", 3} => {:defaults, %{"locked" => false}}}
    assert {:ok, %{changed: 1}} = ActorSync.migrate(opts, steps, :commit)
    start_supervised!({ActorSync, opts})
    :ok = UpgradedDoor.create(World, %UpgradedDoor{id: "b", room: "East"}, motion: @motion)
    assert {:ok, %UpgradedDoor{locked: false}} = UpgradedDoor.fetch(World, "a")
    assert {:ok, %UpgradedDoor{locked: true}} = UpgradedDoor.fetch(World, "b")
  end

  test "invalid strings and placements are rejected before publication" do
    pid = Process.whereis(World)
    door = Door.new("a", "West")
    assert {:error, :entity} = Door.create(World, %{door | id: <<255>>}, motion: @motion)

    assert {:error, :placement} =
             Door.create(World, door, motion: @motion, group: "a", group: "b")

    assert {:error, :invalid_parent} = Door.create(World, door, parent_id: "absent")
    :ok = Door.create(World, door, motion: @motion, group: "building", grounded: true)
    assert {:error, :values} = Door.put_fields(World, "a", room: <<255>>, open?: true)
    assert Process.whereis(World) == pid
    assert {:ok, ^door} = Door.fetch(World, "a")
    assert %{"grounded" => true, "group" => "building"} = ActorSync.status(World).entities["a"]
    :ok = ActorSync.delete(World, "a")
    assert {:error, :entity} = Door.create(World, door, motion: @motion)
  end

  test "mounted child follows its parent through a regroup and restart", %{opts: opts} do
    :ok = Flight.seed(World)
    :ok = Dredger.request_grapple(World, "dredger-07", true)
    :ok = Winch.put_fields(World, "winch-07", %{line_m: 3.5})
    :ok = ActorSync.regroup(World, "dredger-07", "tow")
    stop_supervised!(ActorSync)
    start_supervised!({ActorSync, opts})
    assert {:ok, %Winch{line_m: 3.5}} = Winch.fetch(World, "winch-07")
    assert {:ok, ship} = Dredger.fetch(World, "dredger-07")
    assert Dredger.grapple_state(ship) == :opening_requested
    assert ship.target == "comet-07"

    assert %{"group" => "tow", "parent_id" => "dredger-07"} =
             ActorSync.status(World).entities["winch-07"]
  end

  test "concurrent creates cannot overwrite an existing instance" do
    results =
      1..8
      |> Task.async_stream(fn i ->
        Door.create(World, Door.new("shared", to_string(i)), motion: @motion)
      end)
      |> Enum.frequencies()

    assert results == %{{:ok, :ok} => 1, {:ok, {:error, :already_exists}} => 7}
  end

  test "wire peer sees the request, returns a complete family sample and releases authority" do
    :ok = Flight.seed(World)

    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, 17293, [:binary, active: false, packet: :line])

    peer = {socket, ""}

    send_msg(peer, "hello", %{
      "key" => "local-demo",
      "role" => "physics",
      "field_bindings" => 1,
      "attached_fields" => 1,
      "schemas" => %{"dredger" => 1, "winch" => 1, "door" => 3}
    })

    welcome = read(peer, "welcome")

    assert welcome["field_bindings"]["dredger"]["grapple_open"]["writer"] ==
             "unreal_while_granted"

    peer = {socket, welcome["session"]}
    assert read(peer, "begin")["count"] == 2

    rows =
      for _ <- 1..2, into: %{} do
        row = read(peer, "item")["entity"]
        {row["entity_id"], row}
      end

    assert rows["dredger-07"]["fields"]["target_id"] == "comet-07"
    assert rows["winch-07"]["parent_id"] == "dredger-07"
    baseline = read(peer, "end")
    send_msg(peer, "ready", %{"ref" => baseline["id"]})
    send_msg(peer, "acquire", %{"group" => "dredger-07", "rev" => baseline["rev"]})
    grant = read(peer, "grant")
    assert Map.keys(grant["bodies"]) == ["dredger-07"]

    assert {:error, :field_authority} =
             Dredger.put_fields(World, "dredger-07", target: "wrong", grapple_open: true)

    :ok = Dredger.request_grapple(World, "dredger-07", true)
    fields = read(peer, "put")["entity"]["fields"]

    assert fields == %{
             "target_id" => "comet-07",
             "grapple_open" => false,
             "grapple_requested_open" => true
           }

    {:ok, ship} = Dredger.fetch(World, "dredger-07")
    assert Dredger.grapple_state(ship) == :opening_requested
    payload = Map.take(grant, ~w(group token bodies at))
    partial = %{"dredger-07" => %{"grapple_open" => true}}
    send_msg(peer, "sample", Map.merge(payload, %{"seq" => 1, "properties" => partial}))
    assert read(peer, "error")["reason"] == "invalid_properties"
    assert {:ok, ^ship} = Dredger.fetch(World, "dredger-07")
    complete = Map.put(partial, "winch-07", %{"line_m" => 8.0})
    sample = Map.merge(payload, %{"seq" => 2, "properties" => complete})
    send_msg(peer, "sample", sample)
    send_msg(peer, "ping", %{})
    read(peer, "pong")
    assert {:ok, %Dredger{grapple_open: true}} = Dredger.fetch(World, "dredger-07")
    assert {:ok, %Winch{line_m: 8.0}} = Winch.fetch(World, "winch-07")
    send_msg(peer, "release", %{sample | "seq" => 3})
    read(peer, "released")
    assert :ok = Dredger.put_fields(World, "dredger-07", grapple_open: false)
    :gen_tcp.close(socket)
  end

  defp send_msg({s, session}, kind, data) do
    base = %{
      "kind" => kind,
      "world" => "demo",
      "session" => session,
      "v" => 1,
      "id" => Integer.to_string(System.unique_integer([:positive]))
    }

    :ok = :gen_tcp.send(s, [JSON.encode!(Map.merge(base, data)), "\n"])
  end

  defp read({s, _}, kind) do
    {:ok, line} = :gen_tcp.recv(s, 0, 3000)
    msg = JSON.decode!(line)
    assert msg["kind"] == kind, inspect(msg)
    msg
  end

  test "the UE 5.9 export agrees with both host types and catches a changed writer" do
    game = JSON.decode!(File.read!("fixtures/entity-ue59.json"))
    types = ActorSync.Entity.types([Dredger, Winch])
    input = %{released: types, candidate: types, game: game}
    assert %{ok: true, findings: []} = ActorSync.Preflight.check(input)

    bad =
      update_in(input, [:game, "types", "dredger", "bindings"], fn rows ->
        Enum.map(rows, fn
          %{"field" => "grapple_open"} = row -> %{row | "writer" => "elixir"}
          row -> row
        end)
      end)

    assert %{ok: false, findings: [%{field: "grapple_open", reason: :writer}]} =
             ActorSync.Preflight.check(bad)
  end

  test "declaration errors fail at compile time" do
    for bad <- [
          "synced :id, :integer, authority: :elixir",
          "synced :v, :boolean, authority: :elixir, default: 0",
          "synced :v, :string, authority: :both",
          "synced :v, :string, authority: :elixir, default: <<255>>",
          "synced :v, :integer, default: 0",
          "synced :v, :double, authority: :elixir, typo: true",
          "synced :v, :integer, authority: :elixir, authority: :elixir",
          "synced :v, :integer, authority: :elixir\nsynced :w, :integer, wire: \"v\", authority: :elixir",
          "synced :v, :integer, authority: :elixir\nsynced :v, :integer, wire: \"w\", authority: :elixir"
        ] do
      assert_raise ArgumentError, fn ->
        Code.compile_string("""
        defmodule InvalidEntityExample do
          import ActorSync.Entity, only: [entity: 3]
          entity "bad", version: 1, binding: :placed_only do
            #{bad}
          end
        end
        """)
      end
    end
  end
end
