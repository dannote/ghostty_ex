defmodule Ghostty.PTYTest do
  use ExUnit.Case, async: false

  @pty_event_timeout_ms 3_000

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
    test "reports a cwd the child cannot enter", %{tmp_dir: dir} do
      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: "/bin/sh", cwd: Path.join(dir, "missing"))

      assert message =~ "chdir_failed"
    end

    test "fails when the child does not launch within reader_start_timeout" do
      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: "/bin/sh", reader_start_timeout: 0)

      assert message =~ "pty_start_timeout"
    end

    test "rejects invalid reader start timeout" do
      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: "/bin/sh", reader_start_timeout: -1)

      assert message =~ "reader_start_timeout"
    end
  end

  describe "child lifecycle" do
    test "reports an immediate nonzero exit after a successful launch" do
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", "printf done; exit 42"])

      pid = Ghostty.PTY.os_pid(pty)
      assert_receive {:data, "done"}, @pty_event_timeout_ms
      assert_receive {:exit, 42}, @pty_event_timeout_ms
      assert Ghostty.PTY.os_pid(pty) == pid
      assert_close(pty)
    end

    test "reports signal termination as a nonzero exit" do
      {:ok, pty} = Ghostty.PTY.start_link(cmd: "/bin/sh", args: ["-c", "kill -TERM $$"])

      assert_receive {:exit, 143}, @pty_event_timeout_ms
      assert_close(pty)
    end

    @tag :tmp_dir
    test "reports a failed exec from start_link", %{tmp_dir: dir} do
      assert {:error, {:pty_open_failed, message}} =
               Ghostty.PTY.start_link(cmd: Path.join(dir, "missing"))

      assert message =~ "exec_failed"
      refute_received {:exit, _}
    end

    test "reports an exit with unknown status when the monitor disappears" do
      {:ok, pty} =
        Ghostty.PTY.start_link(
          cmd: "/bin/sh",
          args: [
            "-c",
            ~S(read -r line && test "$PPID" -gt 1 && test "$PPID" != "$1" && kill -KILL "$PPID"),
            "sh",
            System.pid()
          ]
        )

      assert :ok = Ghostty.PTY.write(pty, "\r")
      assert_receive {:exit, :unknown}, @pty_event_timeout_ms
      assert_close(pty)
    end

    test "rejects NUL bytes in commands and arguments" do
      for opts <- [[cmd: "/bin/sh" <> <<0>>], [cmd: "/bin/sh", args: [<<97, 0, 98>>]]] do
        assert {:error, {:pty_open_failed, message}} = Ghostty.PTY.start_link(opts)
        assert message =~ "NUL"
      end
    end

    test "resize notifies the foreground process group" do
      {:ok, pty} =
        Ghostty.PTY.start_link(
          cmd: "/bin/sh",
          args: ["-c", ~S(trap 'printf "[resized]"' WINCH; printf '[ready]'; read -r line)]
        )

      wait_until_output("[ready]")
      assert :ok = Ghostty.PTY.resize(pty, 120, 40)
      assert :ok = Ghostty.PTY.write(pty, "\r")
      wait_until_output("[resized]")
      assert_close(pty)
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
