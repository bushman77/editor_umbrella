defmodule Llm.LlamaProcess do
  @moduledoc """
  Opens a port running `llama-server` that cannot outlive the BEAM.

  The server is launched through `priv/llama_wrapper.sh`, which stops it when
  the port's stdin closes. That covers the exits `terminate/2` never sees:
  aborting from the Ctrl+C break menu, or the VM being killed.

  The port's `:os_pid` is `llama-server` itself, not the wrapper.
  """

  @doc """
  Launches `executable` with the given `Port.open/2` options.

  Raises `ErlangError` when it cannot be launched, as `Port.open/2` does. The
  executable is checked here because the port only sees `sh` start.
  """
  @spec open(String.t(), [String.t()], list()) :: port()
  def open(executable, args, port_opts) do
    if System.find_executable(executable) == nil, do: :erlang.error(:eacces)

    shell = System.find_executable("sh") || :erlang.error(:enoent)
    wrapper = Application.app_dir(:llm, "priv/llama_wrapper.sh")

    Port.open({:spawn_executable, shell}, [{:args, [wrapper, executable | args]} | port_opts])
  end
end
