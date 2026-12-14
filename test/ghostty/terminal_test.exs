defmodule Ghostty.TerminalTest do
  use ExUnit.Case, async: true

  import Ghostty.Test

  alias Ghostty.Terminal

  describe "start_link/1" do
    test "creates a terminal with default dimensions" do
      {:ok, term} = Terminal.start_link()
      assert is_pid(term)
      GenServer.stop(term)
    end

    test "creates a terminal with custom dimensions" do
      {:ok, term} = Terminal.start_link(cols: 120, rows: 40)
      assert is_pid(term)
      GenServer.stop(term)
    end

    test "accepts a name option" do
      {:ok, _} = Terminal.start_link(name: :test_terminal)
      assert is_pid(Process.whereis(:test_terminal))
      GenServer.stop(:test_terminal)
    end

    test "rejects zero cols" do
      Process.flag(:trap_exit, true)
      assert {:error, {:invalid_option, msg}} = Terminal.start_link(cols: 0)
      assert msg =~ "cols"
    end

    test "rejects negative rows" do
      Process.flag(:trap_exit, true)
      assert {:error, {:invalid_option, msg}} = Terminal.start_link(rows: -1)
      assert msg =~ "rows"
    end

    test "rejects non-integer cols" do
      Process.flag(:trap_exit, true)
      assert {:error, {:invalid_option, msg}} = Terminal.start_link(cols: "abc")
      assert msg =~ "cols"
    end

    test "rejects negative max_scrollback" do
      Process.flag(:trap_exit, true)
      assert {:error, {:invalid_option, msg}} = Terminal.start_link(max_scrollback: -1)
      assert msg =~ "max_scrollback"
    end

    test "rejects invalid theme colors" do
      Process.flag(:trap_exit, true)

      assert {:error, {:invalid_option, msg}} =
               Terminal.start_link(foreground: {256, 0, 0})

      assert msg =~ "foreground"
    end

    test "rejects invalid palette indices" do
      Process.flag(:trap_exit, true)

      assert {:error, {:invalid_option, msg}} =
               Terminal.start_link(palette: %{256 => {1, 2, 3}})

      assert msg =~ "palette indices"
    end
  end

  describe "theme/1" do
    test "configures defaults and sparse palette entries" do
      {:ok, term} =
        Terminal.start_link(
          foreground: {205, 214, 244},
          background: {30, 30, 46},
          cursor_color: {245, 224, 220},
          palette: %{1 => {243, 139, 168}, 4 => {137, 180, 250}}
        )

      theme = Terminal.theme(term)
      assert theme.foreground == {205, 214, 244}
      assert theme.background == {30, 30, 46}
      assert theme.cursor == {245, 224, 220}
      assert Enum.at(theme.palette, 1) == {243, 139, 168}
      assert Enum.at(theme.palette, 4) == {137, 180, 250}
      assert length(theme.palette) == 256
    end

    test "accepts a sequential palette and resolves ANSI colors" do
      {:ok, baseline} = Terminal.start_link()
      baseline_black = baseline |> Terminal.theme() |> Map.fetch!(:palette) |> Enum.at(0)

      {:ok, term} = Terminal.start_link(palette: [{12, 34, 56}, {78, 90, 123}])
      Terminal.write(term, "\e[31mX")

      assert %{palette: [{12, 34, 56}, {78, 90, 123} | _]} = Terminal.theme(term)
      assert baseline_black != {12, 34, 56}
      assert {"X", {78, 90, 123}, nil, _flags} = term |> Terminal.cells() |> hd() |> hd()
    end

    test "exposes foreground and background in render state" do
      {:ok, term} =
        Terminal.start_link(foreground: {1, 2, 3}, background: {4, 5, 6})

      assert %{foreground: {1, 2, 3}, background: {4, 5, 6}} = Terminal.render_state(term)
    end

    test "tracks OSC overrides separately from configured defaults" do
      {:ok, term} = Terminal.start_link(foreground: {17, 34, 51})

      Terminal.write(term, "\e]10;#aabbcc\e\\")
      assert Terminal.theme(term).foreground == {170, 187, 204}

      Terminal.write(term, "\e]110\e\\")
      assert Terminal.theme(term).foreground == {17, 34, 51}
    end
  end

  describe "write/2" do
    test "writes plain text" do
      {:ok, term} = Terminal.start_link()
      assert :ok = Terminal.write(term, "hello world")
      GenServer.stop(term)
    end

    test "writes VT escape sequences" do
      {:ok, term} = Terminal.start_link()
      assert :ok = Terminal.write(term, "Hello, \e[1mBold\e[0m World!\r\n")
      GenServer.stop(term)
    end

    test "accepts iodata" do
      {:ok, term} = Terminal.start_link()
      assert :ok = Terminal.write(term, ["hello", ?\s, "world"])
      GenServer.stop(term)
    end

    test "ignores unsupported DEC mode 1034 sequences" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)

      assert :ok = Terminal.write(term, ["hello", "\e[?1034h", " world", "\e[?1034l", "!\r\n"])

      {:ok, text} = Terminal.snapshot(term)
      assert text =~ "hello world!"

      GenServer.stop(term)
    end
  end

  describe "snapshot/2" do
    test "returns plain text snapshot" do
      {:ok, term} = term(cols: 40, rows: 5)
      write(term, "Hello World!\r\nLine 2\r\n")
      assert_text(term, "Hello World!")
      assert_text(term, "Line 2")
      GenServer.stop(term)
    end

    test "strips ANSI codes in plain format" do
      {:ok, term} = term(cols: 40, rows: 5)
      write(term, "\e[31mRed\e[0m \e[1mBold\e[0m\r\n")
      assert_text(term, "Red Bold")
      refute_text(term, "\e[")
      GenServer.stop(term)
    end

    test "returns HTML snapshot" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)
      Terminal.write(term, "\e[31mRed\e[0m Text\r\n")
      {:ok, html} = Terminal.snapshot(term, :html)
      assert html =~ "Red"
      GenServer.stop(term)
    end

    test "returns VT snapshot" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)
      Terminal.write(term, "\e[31mRed\e[0m Text\r\n")
      {:ok, vt} = Terminal.snapshot(term, :vt)
      assert is_binary(vt)
      GenServer.stop(term)
    end
  end

  describe "resize/3" do
    test "resizes the terminal" do
      {:ok, term} = Terminal.start_link(cols: 80, rows: 24)
      assert :ok = Terminal.resize(term, 120, 40)
      GenServer.stop(term)
    end

    test "rejects invalid dimensions" do
      {:ok, term} = Terminal.start_link()

      assert_raise ArgumentError, fn -> Terminal.resize(term, 0, 24) end
      assert_raise ArgumentError, fn -> Terminal.resize(term, 80, -1) end

      Terminal.write(term, "still alive\r\n")
      {:ok, text} = Terminal.snapshot(term)
      assert text =~ "still alive"
      GenServer.stop(term)
    end

    test "handles text reflow on resize" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 5)
      Terminal.write(term, "ABCDEFGHIJ")
      Terminal.resize(term, 5, 5)
      {:ok, text} = Terminal.snapshot(term)
      assert text =~ "ABCDE"
      GenServer.stop(term)
    end
  end

  describe "reset/1" do
    test "clears terminal state" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)
      Terminal.write(term, "Some content\r\n")
      Terminal.reset(term)
      {:ok, text} = Terminal.snapshot(term)
      assert String.trim(text) == ""
      GenServer.stop(term)
    end
  end

  describe "cursor/1" do
    test "returns cursor position" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)
      Terminal.write(term, "Hello")
      {col, row} = Terminal.cursor(term)
      assert col == 5
      assert row == 0
      GenServer.stop(term)
    end

    test "tracks cursor across lines" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 5)
      Terminal.write(term, "Line 1\r\nLine 2\r\n")
      {_col, row} = Terminal.cursor(term)
      assert row == 2
      GenServer.stop(term)
    end
  end

  describe "render_state/1" do
    test "returns visible cells, cursor metadata, and mouse modes atomically" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 2)
      Terminal.write(term, "Hi")
      Terminal.write(term, "\e[?1000h\e[?1006h")

      assert %{
               cells: [[{"H", _, _, _}, {"i", _, _, _} | _] | _],
               cursor: %{
                 x: 2,
                 y: 0,
                 visible: true,
                 blinking: false,
                 style: :block,
                 wide_tail: false,
                 color: nil
               },
               mouse: %{
                 tracking: true,
                 normal: true,
                 sgr: true
               }
             } = Terminal.render_state(term)

      GenServer.stop(term)
    end

    test "includes scrollbar state" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 3)

      assert %{scrollbar: %{total: total, offset: offset, len: len}} =
               Terminal.render_state(term)

      assert is_integer(total) and total >= 0
      assert is_integer(offset) and offset >= 0
      assert is_integer(len) and len >= 0

      GenServer.stop(term)
    end

    test "includes focus_reporting state" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 2)
      assert %{focus_reporting: false} = Terminal.render_state(term)

      Terminal.write(term, "\e[?1004h")
      assert %{focus_reporting: true} = Terminal.render_state(term)

      GenServer.stop(term)
    end
  end

  describe "scrollbar/1" do
    test "returns scrollbar map with expected shape" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 3)

      scrollbar = Terminal.scrollbar(term)
      assert %{total: total, offset: offset, len: len} = scrollbar
      assert is_integer(total) and total >= 0
      assert is_integer(offset) and offset >= 0
      assert is_integer(len) and len >= 0

      GenServer.stop(term)
    end

    test "scrollbar changes after writing enough lines to push into scrollback" do
      {:ok, term} = Terminal.start_link(cols: 10, rows: 3, max_scrollback: 100)

      initial = Terminal.scrollbar(term)

      for i <- 1..20 do
        Terminal.write(term, "Line #{i}\r\n")
      end

      after_write = Terminal.scrollbar(term)
      assert after_write.total > initial.total

      GenServer.stop(term)
    end
  end

  describe "focus_reporting?/1" do
    test "tracks focus reporting mode after enable sequence" do
      {:ok, term} = Terminal.start_link()
      refute Terminal.focus_reporting?(term)

      Terminal.write(term, "\e[?1004h")
      assert Terminal.focus_reporting?(term)

      GenServer.stop(term)
    end

    test "tracks focus reporting mode after disable sequence" do
      {:ok, term} = Terminal.start_link()

      Terminal.write(term, "\e[?1004h")
      assert Terminal.focus_reporting?(term)

      Terminal.write(term, "\e[?1004l")
      refute Terminal.focus_reporting?(term)

      GenServer.stop(term)
    end

    test "reset clears focus reporting mode" do
      {:ok, term} = Terminal.start_link()

      Terminal.write(term, "\e[?1004h")
      assert Terminal.focus_reporting?(term)

      Terminal.reset(term)
      refute Terminal.focus_reporting?(term)

      GenServer.stop(term)
    end
  end

  describe "scroll/2" do
    test "scrolls viewport" do
      {:ok, term} = Terminal.start_link(cols: 40, rows: 3, max_scrollback: 100)

      for i <- 1..10 do
        Terminal.write(term, "Line #{i}\r\n")
      end

      assert :ok = Terminal.scroll(term, -3)
      GenServer.stop(term)
    end
  end

  describe "input_key/2" do
    test "encodes enter key" do
      {:ok, term} = Terminal.start_link()
      assert {:ok, "\r"} = Terminal.input_key(term, %Ghostty.KeyEvent{key: :enter})
      GenServer.stop(term)
    end

    test "encodes letter key with utf8" do
      {:ok, term} = Terminal.start_link()

      assert {:ok, "a"} =
               Terminal.input_key(term, %Ghostty.KeyEvent{
                 key: :a,
                 utf8: "a",
                 unshifted_codepoint: ?a
               })

      GenServer.stop(term)
    end

    test "encodes ctrl+c" do
      {:ok, term} = Terminal.start_link()

      assert {:ok, <<3>>} =
               Terminal.input_key(term, %Ghostty.KeyEvent{
                 key: :c,
                 mods: [:ctrl],
                 unshifted_codepoint: ?c
               })

      GenServer.stop(term)
    end

    test "encodes arrow up" do
      {:ok, term} = Terminal.start_link()
      assert {:ok, "\e[A"} = Terminal.input_key(term, %Ghostty.KeyEvent{key: :arrow_up})
      GenServer.stop(term)
    end

    test "encodes escape key" do
      {:ok, term} = Terminal.start_link()
      assert {:ok, "\e"} = Terminal.input_key(term, %Ghostty.KeyEvent{key: :escape})
      GenServer.stop(term)
    end

    test "returns an error for unknown key" do
      {:ok, term} = Terminal.start_link()
      assert {:error, :invalid_key_event} = Terminal.input_key(term, %Ghostty.KeyEvent{key: :nonexistent})
      GenServer.stop(term)
    end

    test "returns an error for unknown action" do
      {:ok, term} = Terminal.start_link()
      assert {:error, :invalid_key_event} = Terminal.input_key(term, %Ghostty.KeyEvent{key: :a, action: :bogus})
      GenServer.stop(term)
    end
  end

  describe "input_mouse/2" do
    test "returns :none when mouse tracking disabled" do
      {:ok, term} = Terminal.start_link()

      assert :none =
               Terminal.input_mouse(term, %Ghostty.MouseEvent{
                 action: :press,
                 button: :left,
                 x: 10.0,
                 y: 5.0
               })

      GenServer.stop(term)
    end

    test "returns an error for unknown button" do
      {:ok, term} = Terminal.start_link()
      assert {:error, :invalid_mouse_event} = Terminal.input_mouse(term, %Ghostty.MouseEvent{button: :nonexistent})
      GenServer.stop(term)
    end
  end

  describe "encode_focus/1" do
    test "encodes focus gained" do
      assert {:ok, "\e[I"} = Terminal.encode_focus(true)
    end

    test "encodes focus lost" do
      assert {:ok, "\e[O"} = Terminal.encode_focus(false)
    end
  end

  describe "effects" do
    test "bell message on BEL character" do
      {:ok, term} = Terminal.start_link()
      Terminal.write(term, "\a")
      assert_receive :bell, 100
      GenServer.stop(term)
    end

    test "pty_write message on DA query" do
      {:ok, term} = Terminal.start_link()
      Terminal.write(term, "\e[c")
      assert_receive {:pty_write, _data}, 100
      GenServer.stop(term)
    end

    test "program_status message on an OSC 7501 report" do
      {:ok, term} = Terminal.start_link(program_status: true)

      Terminal.write(term, "\e]7501;state=working:app=cargo:progress=40\e\\")

      assert_received {:program_status,
                       %{state: :working, kind: nil, progress: 40, id: "", app: "cargo", title: "", message: ""}}

      Terminal.write(term, "\e]7501;state=blocked:kind=permission:id=deploy/eu:msg=#{Base.encode64("Apply?")}\a")

      assert_received {:program_status,
                       %{state: :blocked, kind: :permission, progress: nil, id: "deploy/eu", message: "Apply?"}}

      Terminal.write(term, "\e]7501;state=clear\e\\")
      assert_received {:program_status, %{state: :clear, id: ""}}
      GenServer.stop(term)
    end

    test "answers the OSC 7501 support query only with program_status" do
      {:ok, term} = Terminal.start_link(program_status: true)
      Terminal.write(term, "\e]7501;?\e\\")
      assert_received {:pty_write, "\e]7501;?:states=" <> reply}
      assert String.ends_with?(reply, "\e\\")
      GenServer.stop(term)

      {:ok, term} = Terminal.start_link()
      Terminal.write(term, "\e]7501;?\e\\\e]7501;state=working\e\\")
      refute_received {:pty_write, _data}
      refute_received {:program_status, _report}
      GenServer.stop(term)
    end
  end

  describe "process lifecycle" do
    test "terminal is cleaned up when process stops" do
      {:ok, term} = Terminal.start_link()
      ref = Process.monitor(term)
      GenServer.stop(term)
      assert_receive {:DOWN, ^ref, :process, ^term, :normal}
    end

    test "terminal is cleaned up on crash" do
      Process.flag(:trap_exit, true)
      {:ok, term} = Terminal.start_link()
      ref = Process.monitor(term)
      Process.exit(term, :kill)
      assert_receive {:DOWN, ^ref, :process, ^term, :killed}
    end
  end
end
