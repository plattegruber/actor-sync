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
      events: %{},
      commands: %{}
    }
  end

  def new(motion) do
    %{
      "entity_id" => "tank-1",
      "type" => "fuel_tank",
      "group" => "valve-1",
      "motion" => %{motion | "p" => [0, 20, 0], "v" => [0, 0, 0]},
      "fields" => %{
        "fuel_liters" => 80.0,
        "valve_requested_open" => false,
        "valve_actual_open" => false
      }
    }
  end

  def close_valve(server),
    do: ActorSync.put_fields(server, "tank-1", %{"valve_actual_open" => false})
end
