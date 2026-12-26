# Draft for a future Homebrew/homebrew-core submission. Not submitted.
# BLOCKED on an unverified upstream license (TEO-809): the pinned v0.3.1
# archive has no LICENSE file, so `license` is omitted rather than invented.
# Readiness and blockers: packaging/homebrew-core/READINESS.md in
# Eugene3dotdev/z3store (TEO-1342).
# Kept outside the tap's top-level Formula/ so Homebrew does not load it as
# a tap formula. `brew style` still checks it as a formula.
class Z3store < Formula
  desc "Workspace control plane that keeps Git/JJ databases out of working trees"
  homepage "https://github.com/Eugene3dotdev/z3store"
  url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.3.1.tar.gz"
  sha256 "4e612fb24f0d1b10e9904a360e3163d7a0f46af5d5837fe351149405d36293aa"
  # BLOCKER for homebrew/core: license is unverified because the pinned v0.3.1
  # archive has no LICENSE file (README.md:80-82 links to a missing ./LICENSE;
  # TEO-809). Omitted here instead of declaring an unsubstantiated license;
  # homebrew/core rejects formulae without a verified SPDX `license` stanza.
  head "https://github.com/Eugene3dotdev/z3store.git", branch: "main"

  # Core prefers the current `zig`. z3store pins Zig 0.16, so this needs
  # either a 0.17-compatible release (switch to `depends_on "zig" => :build`)
  # or a reviewer exception; zig@0.16 is deprecated from 2027-10-01.
  depends_on "zig@0.16" => :build

  def install
    system "zig", "build", *std_zig_args(release_mode: :safe)
  end

  test do
    ENV["Z3STORE_ROOT"] = (testpath/"ghq").to_s
    assert_equal (testpath/"ghq").to_s, shell_output("#{bin}/zt root").strip
    assert_match "Usage: zt", shell_output("#{bin}/zt --help 2>&1")
    # From 0.4.0:
    #   assert_equal "zt #{version}", shell_output("#{bin}/zt --version").strip
  end
end
