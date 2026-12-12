defmodule Ghostty.PTYTest do
  use ExUnit.Case, async: false

  @pty_event_timeout_ms 3_000
  @waiting_child [cmd: "/bin/sh", args: ["-c", "printf '[ready]'; read -r line"]]

  describe "start_link/1" do
    test "captures command output" do
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", "printf hello_from_pty"])
      wait_until_output("hello_from_pty")
      assert_close(pty)
    end

    test "writes to child stdin" do
      {:ok, pty} =
        Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", ~S(IFS= read -r line && printf 'child:%s' "$line")])

      assert :ok = Ghostty.PTY.write(pty, "echo_this\r")
      wait_until_output("child:echo_this")
      assert_close(pty)
    end

    test "reports exit after short output-only commands" do
      for _ <- 1..50 do
        {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", "printf ok"])
        assert_receive {:data, "ok"}, @pty_event_timeout_ms
        assert_receive {:exit, 0}, @pty_event_timeout_ms
        assert_close(pty)
      end
    end

    test "child sees a real TTY" do
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", "test -t 0 && printf '[tty]'"])
      wait_until_output("[tty]")
      assert_close(pty)
    end

    test "passes argv entries without shell joining" do
      {:ok, pty} =
        Ghostty.PTY.start_link(
          cmd: "/bin/sh",
          args: ["-c", ~S(test "$#" -eq 1 && printf '[%s]' "$1"), "sh", "hello world"]
        )

      wait_until_output("[hello world]")
      assert_close(pty)
    end

    test "resize does not crash" do
      {:ok, pty} = Ghostty.PTY.start_link(@waiting_child)
      wait_until_output("[ready]")
      assert :ok = Ghostty.PTY.resize(pty, 120, 40)
      assert_close(pty)
    end

    test "accepts configurable reader start timeout" do
      {:ok, pty} = Ghostty.PTY.start_link(@waiting_child ++ [reader_start_timeout: @pty_event_timeout_ms])
      wait_until_output("[ready]")
      assert_close(pty)
    end

    test "sets and removes environment variables for the child only" do
      System.put_env("GHOSTTY_PTY_TEST_REMOVED", "inherited")
      on_exit(fn -> System.delete_env("GHOSTTY_PTY_TEST_REMOVED") end)

      {:ok, pty} =
        Ghostty.PTY.start_link(
          cmd: "/bin/sh",
          args: ["-c", ~S(printf '[%s|%s]' "$GHOSTTY_PTY_TEST_SET" "${GHOSTTY_PTY_TEST_REMOVED-removed}")],
          env: [{"GHOSTTY_PTY_TEST_SET", "set"}, {"GHOSTTY_PTY_TEST_REMOVED", nil}]
        )

      wait_until_output("[set|removed]")
      assert System.get_env("GHOSTTY_PTY_TEST_REMOVED") == "inherited"
      assert_close(pty)
    end

    @tag :tmp_dir
    test "runs in cwd, resolves PATH there, and preserves argv[0]", %{tmp_dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir!(bin)
      File.mkdir_p!(Path.join(dir, "first/ghostty-test-sh"))
      File.ln_s!("/bin/sh", Path.join(bin, "ghostty-test-sh"))

      {:ok, pty} =
        Ghostty.PTY.start_link(
          cmd: "ghostty-test-sh",
          args: ["-c", ~S(test -x "bin/$0" && printf '[%s]' "$0")],
          cwd: dir,
          env: [{"PATH", "first:bin"}]
        )

      wait_until_output("[ghostty-test-sh]")
      assert_close(pty)
    end

    @tag :tmp_dir
    test "runs executable shell scripts without a shebang", %{tmp_dir: dir} do
      script = Path.join(dir, "script")
      File.write!(script, ~S(printf '[%s]' "$1"))
      File.chmod!(script, 0o700)

      {:ok, pty} = Ghostty.PTY.start_link(cmd: script, args: ["hello world"])
      wait_until_output("[hello world]")
      assert_close(pty)
    end

    test "os_pid is the child's process id" do
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", ~S(printf 'pid=%s;' $$)])

      wait_until_output("pid=#{Ghostty.PTY.os_pid(pty)};")
      assert_close(pty)
    end

    @tag :tmp_dir
    test "rejects a cwd that is not a directory", %{tmp_dir: dir} do
      Process.flag(:trap_exit, true)

      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: "/bin/sh", cwd: Path.join(dir, "missing"))

      assert message =~ "cwd"
    end

    test "rejects invalid reader start timeout" do
      Process.flag(:trap_exit, true)

      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: "/bin/sh", reader_start_timeout: -1)

      assert message =~ "reader_start_timeout"
    end
  end

  defp assert_close(pty) do
    ref = Process.monitor(pty)
    assert :ok = Ghostty.PTY.close(pty)
    assert_receive {:DOWN, ^ref, :process, ^pty, _reason}, @pty_event_timeout_ms
  end

  defp wait_until_output(expected) do
    deadline = System.monotonic_time(:millisecond) + @pty_event_timeout_ms
    collect_until_output(expected, "", deadline)
  end

  defp collect_until_output(expected, output, deadline) do
    if output =~ expected do
      :ok
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:data, data} ->
          collect_until_output(expected, output <> data, deadline)

        {:exit, status} ->
          flunk("PTY exited with status #{inspect(status)} before output #{inspect(expected)}. Output:\n#{output}")
      after
        remaining ->
          flunk("Timed out waiting for output #{inspect(expected)}. Output:\n#{output}")
      end
    end
  end
end
