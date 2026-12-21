class Gitstore < Formula
  desc "Separate .git and .jj databases from working trees for cloud-synced folders"
  homepage "https://github.com/Eugene3dotdev/z3store"

  url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.2.2.tar.gz"
  version "0.2.2"
  sha256 "c33fc5a6ea001b2d2027aa5d5457702724b6e3164871d375d08f2e697509ba27"
  license "MIT"

  head "https://github.com/Eugene3dotdev/z3store.git", branch: "main"

  deprecate! date: "2026-07-05", because: "renamed to z3store (CLI: zt); brew install eugene3dotdev/tap/z3store"

  depends_on "zig@0.16" => :build

  conflicts_with "z3store", because: "both install store managers for the same data layout"

  def install
    system "zig", "build", "-Doptimize=ReleaseSafe", "--prefix", prefix
  end

  test do
    assert_match "Usage: gitstore", shell_output("#{bin}/gitstore --help 2>&1")
    system bin/"gitstore", "init"
  end
end
