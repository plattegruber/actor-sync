Code.require_file("../examples/entities.exs", __DIR__)

defmodule EntityDriver do
  alias Demo.{Dredger, Flight, Winch, World}

  def start(path, port) do
    new? = not File.exists?(path)
    {:ok, _} = ActorSync.start_link(Flight.options(path, port))
    if new?, do: :ok = Flight.seed(World)
    reply(%{listening: true})
    for line <- IO.stream(:stdio, :line), do: reply(handle(String.trim(line)))
  end

  defp reply(data), do: IO.puts("SYNC " <> JSON.encode!(data))

  defp handle("status") do
    s = ActorSync.status(World)
    {:ok, ship} = Dredger.fetch(World, "dredger-07")
    {:ok, winch} = Winch.fetch(World, "winch-07")

    %{
      live: s.connected,
      session: s.session,
      errors: s.rejections,
      groups: s.active_groups,
      count: map_size(s.entities),
      at: s.entities[ship.id]["motion"]["at"],
      x: hd(s.entities[ship.id]["motion"]["p"]),
      target: ship.target,
      state: to_string(Dredger.grapple_state(ship)),
      line: winch.line_m,
      writer: to_string(s.field_owners[ship.id]["grapple_open"])
    }
  end

  defp handle("request") do
    :ok = Dredger.request_grapple(World, "dredger-07", true)
    :ok = Winch.put_fields(World, "winch-07", setpoint_m: 8.0)
    %{requested: true}
  end

  defp handle("conflict") do
    {:error, :field_authority} =
      Dredger.put_fields(World, "dredger-07", target: "wrong", grapple_open: false)

    {:ok, %{target: "comet-07"}} = Dredger.fetch(World, "dredger-07")
    %{rejected: true}
  end

  defp handle("offline") do
    :ok =
      Dredger.put_fields(World, "dredger-07",
        target: "comet-19",
        grapple_requested_open: false,
        grapple_open: false
      )

    :ok = Winch.put_fields(World, "winch-07", setpoint_m: 2.0, line_m: 2.0)
    %{updated: true}
  end
end

[path, port] = System.argv()
EntityDriver.start(path, String.to_integer(port))
