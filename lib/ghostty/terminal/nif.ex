defmodule Ghostty.Terminal.Nif do
  @moduledoc false

  @version Mix.Project.config()[:version]

  @ghostty_vt_lib (case :os.type() do
                     {:unix, :darwin} -> "lib/libghostty-vt.dylib"
                     _ -> "lib/libghostty-vt.so"
                   end)

  use ZiglerPrecompiled,
    otp_app: :ghostty,
    base_url: "https://github.com/dannote/ghostty_ex/releases/download/v#{@version}",
    version: @version,
    # zigler_precompiled reads its :force_build config only when this option is absent.
    force_build:
      System.get_env("GHOSTTY_BUILD") in ["1", "true"] or
        Application.compile_env(:zigler_precompiled, [:force_build, :ghostty], false),
    targets: ~w(x86_64-linux-gnu aarch64-linux-gnu aarch64-macos-none),
    zig_code_path: "ghostty_nif.zig",
    c: [
      include_dirs: [{:priv, "include"}],
      headers: [ghostty_vt: {:priv, "include/ghostty/vt.h"}, c: "tty_nif.h"],
      link_lib: [{:priv, @ghostty_vt_lib}],
      rpaths: [{:special, "$ORIGIN"}]
    ],
    resources: [:TerminalResource, :TtyResource],
    nifs: [
      nif_new: 3,
      nif_set_color: 5,
      nif_set_palette: 2,
      nif_theme: 1,
      nif_vt_write: 2,
      nif_resize: 3,
      nif_reset: 1,
      nif_snapshot: [arity: 2, concurrency: :dirty_cpu],
      nif_scroll: 2,
      nif_get_cursor: 1,
      nif_set_effect_pid: 3,
      nif_encode_key: 6,
      nif_encode_mouse: 6,
      nif_encode_focus: 1,
      nif_render_cells: [arity: 1, concurrency: :dirty_cpu],
      nif_render_state: [arity: 1, concurrency: :dirty_cpu],
      nif_mouse_modes: 1,
      nif_scrollbar: 1,
      nif_focus_mode: 1,
      nif_tty_open: 2,
      nif_tty_write: 2,
      nif_tty_close: 1
    ]
end
