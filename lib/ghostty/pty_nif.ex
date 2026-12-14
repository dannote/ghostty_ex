defmodule Ghostty.PTY.Nif do
  @moduledoc false

  @version Mix.Project.config()[:version]

  use ZiglerPrecompiled,
    otp_app: :ghostty,
    base_url: "https://github.com/dannote/ghostty_ex/releases/download/v#{@version}",
    version: @version,
    # zigler_precompiled reads its :force_build config only when this option is absent.
    force_build:
      System.get_env("GHOSTTY_BUILD") in ["1", "true"] or
        Application.compile_env(:zigler_precompiled, [:force_build, :ghostty], false),
    targets: ~w(x86_64-linux-gnu aarch64-linux-gnu aarch64-macos-none),
    zig_code_path: "pty_nif.zig",
    c: [headers: [c: "pty_nif.h"]],
    resources: [:PtyResource],
    nifs: [
      nif_pty_open: [arity: 8, concurrency: :dirty_io],
      nif_pty_write: 2,
      nif_pty_resize: 3,
      nif_pty_os_pid: 1,
      nif_pty_close: 1
    ]
end
