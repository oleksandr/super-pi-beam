defmodule SampleHarness.Triage do
  @moduledoc """
  A harness as a third party writes it. `SampleHarness.TriageTest` tests it with
  `SuperPi.Testing.HarnessCase`.
  """

  use SuperPi.Harness,
    id: "sample-triage",
    name: "Sample Triage",
    description: "Sorts incoming tickets",
    effort: "low",
    mode: "accept-edits",
    max_mode: "accept-edits",
    workspace: %{"kind" => "none"},
    tools: {:only, ["todo"]},
    prompt: "You triage tickets.",
    plugins: [SuperPi.Plugins.Todo, SuperPi.Plugins.Permissions]
end
