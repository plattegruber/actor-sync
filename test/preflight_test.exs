defmodule PreflightTest do
  use ExUnit.Case
  alias ActorSync.Preflight

  defp spec do
    v1 = %{version: 1, binding: :spawn_if_missing, fields: [{"fuel", :double, :elixir}]}
    v2 = %{v1 | version: 2, fields: [{"temperature", :double, :elixir} | v1.fields]}
    released = %{"tank" => v1, "engine" => v1, "gauge" => v1}

    fuel = %{
      "field" => "fuel",
      "property" => "RenamedFuel",
      "type" => "double",
      "writer" => "elixir"
    }

    temp = %{fuel | "field" => "temperature", "property" => "Heat"}

    game = %{
      "versions" => %{"tank" => 2, "engine" => 1, "gauge" => 1},
      "types" => %{
        "tank" => %{"bindings" => [fuel, temp]},
        "engine" => %{"bindings" => [fuel]},
        "gauge" => %{"bindings" => [fuel]}
      }
    }

    entities =
      for n <- 1..48, into: %{} do
        id = "tank-#{n}"

        {id,
         %{
           "entity_id" => id,
           "type" => "tank",
           "schema" => 1,
           "fields" => %{"fuel" => 422.125},
           "motion" => JSON.decode!(File.read!("fixtures/v1.json"))["motion"]
         }}
      end

    %{
      released: released,
      candidate: %{released | "tank" => v2},
      game: game,
      snapshot: %{entities: entities, secret: "never-log-me"}
    }
  end

  test "one CI report collects affected rows and every reflected mismatch without changing input" do
    input =
      spec()
      |> put_in(
        [:game, "types", "engine", "bindings", Access.at(0), "writer"],
        "unreal_while_granted"
      )
      |> put_in([:game, "types", "gauge", "bindings", Access.at(0), "type"], "missing")

    report = Preflight.check(input)
    refute report.ok

    assert Enum.any?(
             report.findings,
             &match?(%{category: :migration, field: "temperature", affected: 48}, &1)
           )

    assert Enum.any?(
             report.findings,
             &match?(%{category: :client, type: "engine", reason: :writer}, &1)
           )

    assert Enum.any?(
             report.findings,
             &match?(%{category: :client, type: "gauge", reason: :missing_target}, &1)
           )

    text = Preflight.text(report)
    assert text =~ "tank.temperature missing_field"
    assert text =~ "affected=48"

    for output <- [JSON.encode!(report), text] do
      refute output =~ "never-log-me"
      refute output =~ "422.125"
    end
  end

  test "renamed targets pass, semantic or unversioned changes require review" do
    input = Map.delete(spec(), :snapshot)
    assert Preflight.check(input).ok

    input =
      input
      |> put_in([:candidate, "tank", :version], 1)
      |> put_in([:game, "versions", "tank"], 1)
      |> put_in([:candidate, "gauge", Access.key(:semantics)], %{"fuel" => "gallons"})

    result = Preflight.check(input)
    refute result.ok
    assert Enum.count(result.findings, &(&1.reason == :unchanged_version)) == 2
    assert Enum.any?(result.findings, &(&1.reason == :changed_semantics and &1.field == "fuel"))
  end

  test "only explicitly compatible older clients can pass preflight" do
    input = spec() |> Map.delete(:snapshot) |> put_in([:game, "versions", "tank"], 1)
    input = put_in(input, [:game, "types", "tank"], input.game["types"]["engine"])
    refute Preflight.check(input).ok

    assert Preflight.check(Map.put(input, :compatible_types, Map.take(input.released, ["tank"]))).ok
  end

  test "Mix task fails and succeeds with read-only inputs" do
    folder = Path.join(System.tmp_dir!(), "actor-check-#{System.os_time()}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)
    config = Path.join(folder, "check.exs")
    store = Path.join(folder, "snapshot")
    input = spec()
    snapshot = JSON.encode!(input.snapshot.entities)
    File.write!(store, snapshot)
    File.chmod!(store, 0o400)
    # Generate a trusted local config that loads only this disposable snapshot.
    configure = fn config_input ->
      spec = inspect(Map.delete(config_input, :snapshot), limit: :infinity)

      File.write!(
        config,
        "Map.put(#{spec}, :snapshot, %{entities: JSON.decode!(File.read!(#{inspect(store)}))})"
      )
    end

    configure.(input)
    run = fn -> Mix.Tasks.ActorSync.Check.run([config, "--json"]) end
    out = ExUnit.CaptureIO.capture_io(fn -> assert_raise Mix.Error, run end)
    assert out =~ ~s("affected":48)
    refute out =~ "422.125"
    refute out =~ "never-log-me"
    assert File.read!(store) == snapshot

    matching =
      %{input | candidate: input.released}
      |> put_in([:game, "versions", "tank"], 1)
      |> put_in([:game, "types", "tank"], input.game["types"]["engine"])

    configure.(matching)
    ok = ExUnit.CaptureIO.capture_io(run)
    assert JSON.decode!(ok) == %{"ok" => true, "findings" => []}
    assert File.read!(store) == snapshot
  end
end
