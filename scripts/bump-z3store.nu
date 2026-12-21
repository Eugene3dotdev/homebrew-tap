# Bump Formula/z3store.rb via `brew bump-formula-pr` (TEO-1342).
# Runs under Nu 0.108.0 (pinned in .github/workflows/bump.yml).

const formula = "eugene3dotdev/tap/z3store"
const stable_version = '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z'

# Nu 0.108 can pass stdout down a pipeline even when the command failed.
def checked-json [source: string] {
  let result = $in
  if $result.exit_code != 0 {
    error make { msg: $"($source) failed with exit code ($result.exit_code)" }
  }
  try {
    $result.stdout | from json --strict
  } catch {
    error make { msg: $"invalid JSON from ($source)" }
  }
}

def gh-list [source: string, valid: closure] {
  let rows = ($in | checked-json $source)
  if ($rows | describe --detailed).type != "list" or not ($rows | all $valid) {
    error make { msg: $"unexpected response from ($source)" }
  }
  $rows
}

def livecheck-tag [] {
  let data = (^brew livecheck --formula --json $formula | complete | checked-json "brew livecheck")
  match $data {
    [{version: {latest: $v}}] if ($v | describe) == "string" => $"v($v)"
    _ => { error make { msg: "unexpected response from brew livecheck" } }
  }
}

def newer [a: string, b: string] {
  # Canonical components have no padding. Compare digit counts first so
  # distinct versions larger than Nu's integer range stay distinct.
  for pair in ($a | split row "." | zip ($b | split row ".")) {
    if $pair.0 == $pair.1 { continue }
    let x = ($pair.0 | str length)
    let y = ($pair.1 | str length)
    if $x != $y { return ($x > $y) }
    return ($pair.0 > $pair.1)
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

      $dispatch_tag
    }
    "workflow_dispatch" => {
      let input_tag = ($env.INPUT_TAG? | default "")
      if ($input_tag | is-empty) {
        livecheck-tag
      } else {
        $input_tag
      }
    }
    "schedule" => { livecheck-tag }
    _ => {
      error make { msg: $"unsupported GITHUB_EVENT_NAME '($event_name)'" }
    }
  }

  let version = ($tag | str substring 1..)
  if not ($tag | str starts-with "v") or $version !~ $stable_version {
    error make { msg: $"refusing tag '($tag)': expected vX.Y.Z" }
  }
  if $event_name == "repository_dispatch" and $env.DISPATCH_VERSION != $version {
    error make { msg: $"payload version '($env.DISPATCH_VERSION)' does not match tag '($tag)'" }
  }

  let info = (^brew info --json=v2 $formula | complete | checked-json "brew info")
  let current = match $info {
    {formulae: [{versions: {stable: $v}}]} if ($v | describe) == "string" and $v =~ $stable_version => $v
    _ => { error make { msg: "unexpected response from brew info" } }
  }
  if not (newer $version $current) {
    print $"z3store ($current) is current; ($tag) is not newer"
    exit 0
  }

  # Homebrew 7.0.12 pushes `bump-<formula>-<version>` before opening the PR.
  # Skip when an open PR already exists (by head branch or title), and delete
  # any orphaned remote bump branch so a retry does not hit a non-fast-forward
  # push rejection.
  let branch = $"bump-z3store-($version)"
  let is_pr = { |pr| ($pr.number? | describe) == "int" and $pr.number > 0 }

  let open_by_head = (
    ^gh pr list --repo $repo --state open --head $branch --json number
    | complete
    | gh-list "gh pr list by head" $is_pr
  )
  if ($open_by_head | is-not-empty) {
    print $"bump PR for ($version) already open on branch ($branch): #($open_by_head.0.number)"
    exit 0
  }

  let open_by_title = (
    ^gh pr list --repo $repo --state open --search $"z3store ($version) in:title" --json number
    | complete
    | gh-list "gh pr list by title" $is_pr
  )
  if ($open_by_title | is-not-empty) {
    print $"bump PR for ($version) already open: #($open_by_title.0.number)"
    exit 0
  }

  let exact_ref = $"refs/heads/($branch)"
  let existing_refs = (
    ^gh api $"repos/($repo)/git/matching-refs/heads/($branch)"
    | complete
    | gh-list "gh api matching-refs" { |entry|
      ($entry.ref? | describe) == "string" and ($entry.ref | str starts-with $exact_ref)
    }
    | where ref == $exact_ref
  )
  if ($existing_refs | is-not-empty) {
    print $"removing orphaned bump branch ($branch) with no open PR"
    ^gh api --method DELETE $"repos/($repo)/git/refs/heads/($branch)"
  }

  ^brew bump-formula-pr --no-browse --no-fork --version $version $formula
}
