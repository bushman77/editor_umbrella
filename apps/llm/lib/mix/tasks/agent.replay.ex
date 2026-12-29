defmodule Mix.Tasks.Agent.Replay do
  use Mix.Task
  @shortdoc "Replay a saved Groundside report locally without inference"

  @impl true
  @spec run([String.t()]) :: :ok
  def run(args) do
    {opts, paths} = OptionParser.parse!(args, strict: [simulate: :boolean])
    unless length(paths) == 1, do: Mix.raise("Usage: mix agent.replay [--simulate] report.json")
    report = paths |> hd() |> File.read!() |> Jason.decode!()
    {files, cases} = Llm.Evaluation.Groundside.load!()
    summary = Llm.Evaluation.Replay.run(files, cases, report, opts[:simulate] == true)
    Mix.shell().info(Jason.encode!(summary, pretty: true))
    :ok
  end
end
