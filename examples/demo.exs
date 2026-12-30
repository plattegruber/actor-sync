Code.require_file("tank.exs", __DIR__)

defmodule Demo do
  @behaviour ActorSync.Host
  def options(path, extra \\ []) do
    Keyword.merge(
      [
        name: Demo.World,
        host: Demo,
        store: path,
        world: "demo",
        key: "local-demo",
        transport: :local_dev,
        port: 4141,
        types: %{
          "vessel" => %{
            version: 1,
            binding: :spawn_if_missing,
            fields: [{"callsign", :string, :elixir}, {"mission", :string, :elixir}],
            events: %{
              "cable_snapped" => %{"cable_id" => :entity_id},
              "cargo_arrived" => %{"shipment_id" => :entity_id}
            },
            commands: %{"begin_capture" => %{"target_id" => :entity_id}}
          }
        }
      ],
      extra
    )
  end

  def with_tank(opts) do
    Keyword.update!(opts, :types, &Map.put(&1, "fuel_tank", Demo.Tank.schema()))
  end

  def ensure_tank(server, mode \\ :standalone) do
    entities = ActorSync.status(server).entities

    cond do
      Map.has_key?(entities, "tank-1") -> :ok
      mode == :mounted -> ActorSync.put(server, Demo.Tank.mounted("ship"))
      true -> ActorSync.put(server, Demo.Tank.new(entities["ship"]["motion"]))
    end
  end

  def load(path) do
    case File.read(path) do
      {:ok, data} ->
        :erlang.binary_to_term(data, [:safe])

      {:error, :enoent} ->
        motion = JSON.decode!(File.read!(Path.expand("../fixtures/v1.json", __DIR__)))["motion"]

        e = %{
          "entity_id" => "ship",
          "type" => "vessel",
          "schema" => 1,
          "binding" => "spawn_if_missing",
          "group" => "flight",
          "rev" => 0,
          "fields" => %{"callsign" => "Kite", "mission" => "outbound"},
          "motion" => %{motion | "at" => System.system_time(:millisecond)}
        }

        %{entities: %{"ship" => e}, damage: [], pending: []}
    end
  end

  def save(path, data) do
    File.write!(path <> ".tmp", :erlang.term_to_binary(data), [:sync])
    File.rename!(path <> ".tmp", path)
  end

  def advance(e, t, _) do
    m = e["motion"]
    dt = if e["grounded"] || m["sleeping"], do: 0, else: max(0, t - m["at"]) / 1000
    p = Enum.zip_with(m["p"], m["v"], &(&1 + dt * &2))
    %{e | "motion" => %{m | "p" => p, "at" => max(t, m["at"])}}
  end

  # The example host alone authorizes the shipment. Do not trust a reported
  # position or rely solely on the sender reusing an event ID.
  def report(
        d,
        %{"name" => "cargo_arrived", "entity_id" => id, "args" => %{"shipment_id" => shipment}},
        :live
      ) do
    e = d.entities[id]
    deliveries = Map.get(d, :deliveries, [])

    cond do
      id != "ship" or shipment != "shipment-1" -> {d, "denied"}
      shipment in deliveries -> {d, "delivered"}
      d.grants[e["group"]].seq == 0 -> {d, "denied"}
      e["fields"]["mission"] != "outbound" or hd(e["motion"]["p"]) < 150 -> {d, "denied"}
      true -> {Map.put(d, :deliveries, [shipment | deliveries]), "delivered"}
    end
  end

  def report(
        d,
        %{"name" => "request_refill", "entity_id" => id, "args" => %{"liters" => liters}},
        :live
      ) do
    Demo.Tank.refill(d, id, liters)
  end

  def report(d, %{"name" => "cable_snapped"} = m, :live),
    do: {%{d | damage: [m["args"]["cable_id"] | d.damage]}, "recorded"}

  def report(d, m, :reconcile), do: {%{d | pending: [m | d.pending]}, "pending_review"}
end
