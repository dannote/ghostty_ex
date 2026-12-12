defmodule Ghostty.PTY do
  @moduledoc """
  Pseudo-terminal for running interactive programs.

  Uses `forkpty()` to create a real PTY — programs like `vim`, `top`,
  and `htop` work correctly. The child process gets a proper TTY with
  the requested dimensions.

  Output is sent as `{:data, binary}` messages to the calling process.
  Exit is reported as `{:exit, status}` when the child exits naturally.
  Calling `close/1` may suppress the exit message if the child is
  terminated before the reader thread observes the exit.

  ## Examples

      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/bash")
      Ghostty.PTY.write(pty, "echo hello\\n")
      receive do: ({:data, data} -> IO.write(data))

  ## With a terminal

      {:ok, term} = Ghostty.Terminal.start_link(cols: 80, rows: 24)
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/bash", cols: 80, rows: 24)

      # In a loop: forward PTY output to terminal, encode key events back to PTY

  """

  use GenServer

  alias Ghostty.PTY.Nif

  @reader_start_timeout_ms 1_000

  @type option ::
          {:cmd, Path.t()}
          | {:args, [String.t()]}
          | {:cwd, Path.t()}
          | {:env, [{String.t(), String.t() | nil}]}
          | {:cols, pos_integer()}
          | {:rows, pos_integer()}
          | {:reader_start_timeout, timeout()}
          | {:name, GenServer.name()}

  defstruct [:ref, :owner]

  @doc """
  Starts a PTY process linked to the caller.

  Output and exit messages are sent to the calling process.

  ## Options

    * `:cmd` — command to run (default: `$SHELL` or `/bin/sh`)
    * `:args` — argument list (default: `[]`)
    * `:cwd` — the child's working directory (default: the BEAM's)
    * `:env` — environment variables to set for the child, as
      `{name, value}` pairs. A `nil` value removes the variable. The child
      inherits the rest of the BEAM's environment, and `:cmd` is looked up
      on the child's `PATH`.
    * `:cols` — terminal width in columns (default: `80`)
    * `:rows` — terminal height in rows (default: `24`)
    * `:reader_start_timeout` — how long to wait for the PTY reader thread to start (default: `1_000`)
    * `:name` — GenServer name registration

  """
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {server_opts, init_opts} = Keyword.split(opts, [:name])
    init_opts = Keyword.put(init_opts, :owner, self())
    GenServer.start_link(__MODULE__, init_opts, server_opts)
  end

  @doc "Returns a child spec for use in supervision trees."
  def child_spec(opts) do
    id = Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__))

    %{
      id: id,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      shutdown: 5_000
    }
  end

  @doc "Writes data to the PTY (child's stdin)."
  @spec write(GenServer.server(), iodata()) :: :ok
  def write(pty, data) do
    GenServer.call(pty, {:write, IO.iodata_to_binary(data)})
  end

  @doc "Resizes the PTY and sends SIGWINCH to the child."
  @spec resize(GenServer.server(), pos_integer(), pos_integer()) :: :ok
  def resize(pty, cols, rows)
      when is_integer(cols) and cols > 0 and is_integer(rows) and rows > 0 do
    GenServer.call(pty, {:resize, cols, rows})
  end

  @doc "Returns the OS process id of the child."
  @spec os_pid(GenServer.server()) :: pos_integer()
  def os_pid(pty), do: GenServer.call(pty, :os_pid)

  @doc """
  Closes the PTY and terminates the child process.

  Raises if the server does not exist.
  """
  @spec close(GenServer.server()) :: :ok
  def close(pty) do
    GenServer.stop(pty)
  end

  @impl true
  def init(opts) do
    cmd = Keyword.get(opts, :cmd, System.get_env("SHELL") || "/bin/sh")
    args = Keyword.get(opts, :args, [])
    env = child_env(Keyword.get(opts, :env, []))
    cols = Keyword.get(opts, :cols, 80)
    rows = Keyword.get(opts, :rows, 24)
    owner = Keyword.fetch!(opts, :owner)
    reader_start_timeout = Keyword.get(opts, :reader_start_timeout, @reader_start_timeout_ms)

    validate_size!(cols, rows)
    validate_timeout!(reader_start_timeout, :reader_start_timeout)

    cwd = working_directory(Keyword.get(opts, :cwd))
    paths = executable_paths(cmd, env)
    env = Enum.map(env, fn {name, value} -> name <> "=" <> value end)
    ref = Nif.nif_pty_open(paths, [cmd | args], cols, rows, self(), cwd, env)
    wait_until_reader_ready(reader_start_timeout)
    {:ok, %__MODULE__{ref: ref, owner: owner}}
  rescue
    e in [ErlangError, ArgumentError] ->
      {:stop, {:pty_open_failed, Exception.message(e)}}
  end

  @impl true
  def terminate(_reason, state) do
    if state.ref, do: Nif.nif_pty_close(state.ref)
  end

  @impl true
  def handle_call({:write, data}, _from, state) do
    Nif.nif_pty_write(state.ref, data)
    {:reply, :ok, state}
  end

  def handle_call({:resize, cols, rows}, _from, state) do
    Nif.nif_pty_resize(state.ref, cols, rows)
    {:reply, :ok, state}
  end

  def handle_call(:os_pid, _from, state), do: {:reply, Nif.nif_pty_os_pid(state.ref), state}

  @impl true
  def handle_info({:pty_data, data}, state) do
    send(state.owner, {:data, data})
    {:noreply, state}
  end

  def handle_info({:pty_exit, status}, state) do
    send(state.owner, {:exit, status})
    {:noreply, state}
  end

  defp child_env(overrides) when is_list(overrides) do
    Enum.reduce(overrides, System.get_env(), &apply_env_entry/2)
  end

  defp child_env(_overrides), do: raise(ArgumentError, "expected env to be a list of {name, value | nil}")

  defp apply_env_entry({name, value}, env) when is_binary(name) and (is_binary(value) or is_nil(value)) do
    if name == "" or :binary.match(name, ["=", <<0>>]) != :nomatch do
      raise ArgumentError, "expected env names to be nonempty and contain neither '=' nor NUL"
    end

    if is_binary(value) and :binary.match(value, <<0>>) != :nomatch do
      raise ArgumentError, "expected env values without NUL"
    end

    if is_nil(value), do: Map.delete(env, name), else: Map.put(env, name, value)
  end

  defp apply_env_entry(_entry, _env), do: raise(ArgumentError, "expected env entries as {name, value | nil}")

  defp executable_paths(cmd, env) do
    if String.contains?(cmd, "/") or cmd == "" do
      [cmd]
    else
      env
      |> Map.get("PATH", "/bin:/usr/bin")
      |> String.split(":")
      |> Enum.map(fn
        "" -> cmd
        dir -> dir <> "/" <> cmd
      end)
    end
  end

  defp working_directory(nil), do: nil

  defp working_directory(cwd) do
    if is_binary(cwd) and File.dir?(cwd) do
      Path.absname(cwd)
    else
      raise ArgumentError, "expected cwd to be a directory, got: #{inspect(cwd)}"
    end
  end

  defp wait_until_reader_ready(timeout) do
    receive do
      {:pty_ready} -> :ok
    after
      timeout -> raise "PTY reader did not start"
    end
  end

  defp validate_size!(cols, rows)
       when is_integer(cols) and cols > 0 and is_integer(rows) and rows > 0,
       do: :ok

  defp validate_size!(cols, rows) do
    raise ArgumentError,
          "expected cols and rows to be positive integers, got: cols=#{inspect(cols)}, rows=#{inspect(rows)}"
  end

  defp validate_timeout!(:infinity, _name), do: :ok

  defp validate_timeout!(timeout, _name) when is_integer(timeout) and timeout >= 0, do: :ok

  defp validate_timeout!(timeout, name) do
    raise ArgumentError, "expected #{name} to be a non-negative integer or :infinity, got: #{inspect(timeout)}"
  end
end
