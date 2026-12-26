# Bump Formula/z3store.rb via `brew bump-formula-pr` (TEO-1342).
# Runs under Nu 0.108.0 (pinned in .github/workflows/bump.yml).

const formula = "eugene3dotdev/tap/z3store"

def newer [a: string, b: string] {
  let x = ($a | split row "." | each { into int })
  let y = ($b | split row "." | each { into int })
  for i in 0..2 {
    if ($x | get $i) > ($y | get $i) { return true }
    if ($x | get $i) < ($y | get $i) { return false }
  }
  false
}

let bump_token = ($env.HOMEBREW_TAP_BUMP_TOKEN? | default "" | str trim)
if ($bump_token | is-empty) {
  error make {
    msg: "missing secret HOMEBREW_TAP_BUMP_TOKEN: configure a fine-grained PAT or GitHub App token on Eugene3dotdev/homebrew-tap with Contents: write and Pull requests: write"
  }
}

let repo = ($env.GITHUB_REPOSITORY? | default "" | str trim)
if ($repo | is-empty) {
  error make { msg: "missing GITHUB_REPOSITORY environment variable" }
}

let event_name = ($env.GITHUB_EVENT_NAME? | default "")

with-env {
  GH_TOKEN: $bump_token
  HOMEBREW_GITHUB_API_TOKEN: $bump_token
} {
  let tag = match $event_name {
    "repository_dispatch" => {
      # repository_dispatch must carry both tag (vX.Y.Z) and matching version
      # (X.Y.Z); never fall back to livecheck or skip the cross-check.
      let dispatch_tag = ($env.DISPATCH_TAG? | default "")
      let dispatch_version = ($env.DISPATCH_VERSION? | default "")

      if ($dispatch_tag | str trim | is-empty) {
        error make {
          msg: "repository_dispatch payload missing required 'tag' field (expected tag=vX.Y.Z and version=X.Y.Z)"
        }
      }
      if ($dispatch_version | str trim | is-empty) {
        error make {
          msg: "repository_dispatch payload missing required 'version' field (expected tag=vX.Y.Z and version=X.Y.Z)"
        }
      }

      let parsed_dispatch = ($dispatch_tag | parse --regex '^v(?<v>\d+\.\d+\.\d+)$')
      if ($parsed_dispatch | is-empty) {
        error make { msg: $"refusing tag '($dispatch_tag)': expected vX.Y.Z" }
      }
      let expected_version = $parsed_dispatch.0.v
      if $dispatch_version != $expected_version {
        error make {
          msg: $"payload version '($dispatch_version)' does not match tag '($dispatch_tag)'"
        }
      }
      $dispatch_tag
    }
    "workflow_dispatch" => {
      let input_tag = ($env.INPUT_TAG? | default "")
      if ($input_tag | is-empty) {
        let lc = (^brew livecheck --formula --json $formula | from json | first)
        $"v($lc.version.latest)"
      } else {
        $input_tag
      }
    }
    "schedule" => {
      let lc = (^brew livecheck --formula --json $formula | from json | first)
      $"v($lc.version.latest)"
    }
    _ => {
      error make { msg: $"unsupported GITHUB_EVENT_NAME '($event_name)'" }
    }
  }

  # Stable tags only: rc tags must never reach the tap formula.
  let parsed = ($tag | parse --regex '^v(?<v>\d+\.\d+\.\d+)$')
  if ($parsed | is-empty) {
    error make { msg: $"refusing tag '($tag)': expected vX.Y.Z" }
  }
  let version = $parsed.0.v

  let current = (^brew info --json=v2 $formula | from json | get formulae.0.versions.stable)
  if not (newer $version $current) {
    print $"z3store ($current) is current; ($tag) is not newer"
    exit 0
  }

  # Homebrew 7.0.12 pushes `bump-<formula>-<version>` before opening the PR.
  # Skip when an open PR already exists (by head branch or title), and delete
  # any orphaned remote bump branch so a retry does not hit a non-fast-forward
  # push rejection.
  let branch = $"bump-z3store-($version)"

  let open_by_head = (
    ^gh pr list --repo $repo --state open --head $branch --json number
    | from json
  )
  if ($open_by_head | is-not-empty) {
    print $"bump PR for ($version) already open on branch ($branch): #($open_by_head.0.number)"
    exit 0
  }

  let open_by_title = (
    ^gh pr list --repo $repo --state open --search $"z3store ($version) in:title" --json number
    | from json
  )
  if ($open_by_title | is-not-empty) {
    print $"bump PR for ($version) already open: #($open_by_title.0.number)"
    exit 0
  }

  let exact_ref = $"refs/heads/($branch)"
  let existing_refs = (
    ^gh api $"repos/($repo)/git/matching-refs/heads/($branch)"
    | from json
    | where { |entry| ($entry.ref? | default "") == $exact_ref }
  )
  if ($existing_refs | is-not-empty) {
    print $"removing orphaned bump branch ($branch) with no open PR"
    ^gh api --method DELETE $"repos/($repo)/git/refs/heads/($branch)"
  }

  ^brew bump-formula-pr --no-browse --no-fork --version $version $formula
}
