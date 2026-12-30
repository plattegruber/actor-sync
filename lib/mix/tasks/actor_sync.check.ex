defmodule Mix.Tasks.ActorSync.Check do
  use Mix.Task
  @shortdoc "Compare host schemas, reflected bindings and optional stored entities"
  @moduledoc "mix actor_sync.check path/to/check.exs [--json]. See docs/upgrades.md."
  @requirements ["compile"]

  def run(args) do
    {opts, [path]} = OptionParser.parse!(args, strict: [json: :boolean])
    report = load_report(path)
    IO.puts(if opts[:json], do: JSON.encode!(report), else: ActorSync.Preflight.text(report))
    unless report.ok, do: Mix.raise("ActorSync compatibility check failed")
  end

  defp load_report(path) do
    {spec, _} = Code.eval_file(path)
    ActorSync.Preflight.check(spec)
  rescue
    _ -> Mix.raise("Invalid ActorSync preflight input")
  end
end
