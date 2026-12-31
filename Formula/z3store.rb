class Z3store < Formula
  desc "Separate z3store (formerly gitstore) Git/JJ databases from working trees"
  homepage "https://github.com/Eugene3dotdev/z3store"

  url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.3.1.tar.gz"
  sha256 "4e612fb24f0d1b10e9904a360e3163d7a0f46af5d5837fe351149405d36293aa"
  license "MIT"

  head "https://github.com/Eugene3dotdev/z3store.git", branch: "main"

  # z3store is written for Zig 0.16, and Homebrew's `zig` is newer.
  depends_on "zig@0.16" => :build

  conflicts_with "gitstore", because: "both install store managers for the same data layout"

  def install
    system "zig", "build", *std_zig_args(release_mode: :safe)
  end

  test do
    assert_match "Usage: zt", shell_output("#{bin}/zt --help 2>&1")
  end
end
