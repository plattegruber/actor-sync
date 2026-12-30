defmodule ActorSync.MixProject do
  use Mix.Project
  def project, do: [app: :actor_sync, version: "0.1.0", elixir: "~> 1.18", deps: []]
  def application, do: [extra_applications: [:crypto, :logger]]
end
