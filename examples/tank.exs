defmodule Demo.Tank do
  def schema do
    %{
      version: 1,
      binding: :spawn_if_missing,
      fields: [
        {"fuel_liters", :double, :elixir},
        {"valve_requested_open", :boolean, :elixir},
        {"valve_actual_open", :boolean, :unreal_while_granted}
      ],
      events: %{"request_refill" => %{"liters" => :double}},
      commands: %{}
    }
  end

  def new(motion) do
    Map.merge(initial(), %{
      "group" => "valve-1",
      "motion" => %{motion | "p" => [0, 20, 0], "v" => [0, 0, 0]}
    })
  end

  def mounted(parent_id), do: Map.put(initial(), "parent_id", parent_id)

  defp initial do
    %{
      "entity_id" => "tank-1",
      "type" => "fuel_tank",
      "fields" => %{
        "fuel_liters" => 80.0,
        "valve_requested_open" => false,
        "valve_actual_open" => false
      }
    }
  end

  # Accept only with a fresh physical observation under this grant.
  def refill(d, id, liters) do
    tank = d.entities[id]
    fields = tank["fields"]
    total = fields["fuel_liters"] + liters

    if d.grants[tank["group"]].seq > 0 and liters > 0 and total <= 100.0 and
         not fields["valve_actual_open"] and not fields["valve_requested_open"] do
      {:patch, %{"fuel_liters" => total}, "refilled"}
    else
      {d, "denied"}
    end
  end

  def close_valve(server),
    do: ActorSync.put_fields(server, "tank-1", %{"valve_actual_open" => false})
end
