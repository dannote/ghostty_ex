defmodule Ghostty.PTY do
  @moduledoc """
  Pseudo-terminal for running interactive programs.

  The child process gets a controlling terminal with the requested dimensions.

  Output is sent as `{:data, binary}` messages to the calling process.
  Exit is reported as `{:exit, status}` (see `start_link/1`).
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

  The calling process receives `{:data, binary}` and `{:exit, status}`
  messages. Signal exits use `128 + signal_number`. An unavailable exit
  status is reported as `{:exit, :unknown}`.

  If the launch fails, `start_link/1` returns
  `{:error, {:pty_open_failed, message}}`. On OTP 26 and later the caller
  keeps running. On OTP 25 the failure also exits a linked caller that does
  not trap exits.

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
    * `:reader_start_timeout` — how long to wait, in milliseconds, for the child to launch (default: `1_000`)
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

  @doc "Resizes the PTY. The OS notifies the foreground process group with SIGWINCH."
  @spec resize(GenServer.server(), pos_integer(), pos_integer()) :: :ok
  def resize(pty, cols, rows)
      when is_integer(cols) and cols > 0 and is_integer(rows) and rows > 0 do
    GenServer.call(pty, {:resize, cols, rows})
  end

  @doc "Returns the OS PID assigned at launch. The child may already have exited."
  @spec os_pid(GenServer.server()) :: pos_integer()
  def os_pid(pty), do: GenServer.call(pty, :os_pid)

  @doc """
  Closes the PTY and asks the monitor to terminate the child.

  The monitor sends SIGHUP, then SIGKILL if the child survives the grace period.
  If the monitor has exited unexpectedly, the child may survive.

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

    validate_command!(cmd, args)
    cwd = working_directory(Keyword.get(opts, :cwd))
    paths = executable_paths(cmd, env)
    env = Enum.map(env, fn {name, value} -> name <> "=" <> value end)
    timeout_ms = if reader_start_timeout == :infinity, do: nil, else: reader_start_timeout
    ref = Nif.nif_pty_open(paths, [cmd | args], cols, rows, self(), cwd, env, timeout_ms)
    {:ok, %__MODULE__{ref: ref, owner: owner}}
  rescue
    e in [ErlangError, ArgumentError] -> init_failed({:pty_open_failed, Exception.message(e)})
  end

  # On OTP 26 and later, {:error, reason} exits the server normally, so a linked
  # caller that does not trap exits keeps running. OTP 25 only accepts {:stop, reason}.
  defp init_failed(reason) do
    if String.to_integer(System.otp_release()) >= 26, do: {:error, reason}, else: {:stop, reason}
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

  defp validate_command!(cmd, args) do
    unless is_list(args) and Enum.all?([cmd | args], &c_string?/1) do
      raise ArgumentError, "expected cmd and args to be binaries without NUL"
    end
  end

  defp c_string?(value), do: is_binary(value) and :binary.match(value, <<0>>) == :nomatch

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
    if c_string?(cwd) do
      cwd
    else
      raise ArgumentError, "expected cwd to be a binary without NUL, got: #{inspect(cwd)}"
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

  defp validate_timeout!(timeout, _name) when is_integer(timeout) and timeout in 0..4_294_967_295, do: :ok

  defp validate_timeout!(timeout, name) do
    raise ArgumentError,
          "expected #{name} to be a non-negative timeout up to 4_294_967_295 ms or :infinity, got: #{inspect(timeout)}"
  end
end
