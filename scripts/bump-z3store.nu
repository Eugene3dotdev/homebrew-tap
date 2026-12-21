# Bump Formula/z3store.rb via `brew bump-formula-pr`.
# Runs under Nu 0.108.0 (pinned in .github/workflows/bump.yml).

const upstream = "Eugene3dotdev/z3store"
const commit_pattern = '\A[0-9a-f]{40}\z'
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

# A Release's target_commitish can be a branch name. Without the upstream
# dispatch, repeat its proof that the published assets came from this commit.
def verify-checksums [tag: string, commit: string] {
  let dir = (mktemp -d -t "z3store-release.XXXXXXXX")
  try {
    let got = (^gh release download $tag --repo $upstream --pattern SHA256SUMS --dir $dir | complete)
    if $got.exit_code != 0 {
      error make { msg: $"cannot download SHA256SUMS for ($tag)" }
    }
    let proof = (^gh attestation verify ($dir | path join "SHA256SUMS")
      --repo $upstream --signer-workflow $"($upstream)/.github/workflows/release.yml"
      --source-ref $"refs/tags/($tag)" --source-digest $commit | complete)
    if $proof.exit_code != 0 {
      error make { msg: $"cannot verify published checksums for ($tag) at ($commit)" }
    }
  } catch {|err|
    ^rm -rf -- $dir
    error make { msg: $err.msg }
  }
  ^rm -rf -- $dir
}

def release-commit [tag: string, expected: string] {
  let release = (^gh api $"repos/($upstream)/releases/tags/($tag)"
    | complete | checked-json "GitHub Release")
  match $release {
    {tag_name: $name, draft: false, prerelease: false, published_at: $date} if (
      $name == $tag and ($date | describe) == "string" and ($date | str trim | is-not-empty)
    ) => {}
    _ => { error make { msg: $"expected a published stable GitHub Release for ($tag)" } }
  }

  # The commits endpoint peels annotated tags, just as the publisher does.
  let named = (^gh api $"repos/($upstream)/commits/refs/tags/($tag)"
    | complete | checked-json "tag commit")
  let commit = ($named.sha? | default "")
  if ($commit | describe) != "string" or $commit !~ $commit_pattern {
    error make { msg: $"invalid commit for ($tag)" }
  }
  if $expected != "" and $commit != $expected {
    error make { msg: $"($tag) names ($commit), expected published commit ($expected)" }
  }
  let target = ($release.target_commitish? | default "")
  if $target =~ $commit_pattern and $target != $commit {
    error make { msg: $"Release target ($target) differs from ($tag) at ($commit)" }
  }
  $commit
}

def archive-sha256 [url: string, commit: string] {
  # Hash the same bytes whose Git archive header we inspected. A later tag
  # move must cause a checksum failure, never a new digest for different code.
  let archive = (^curl -q --fail --silent --show-error --location --proto "=https" $url | complete)
  if $archive.exit_code != 0 { error make { msg: $"cannot fetch ($url)" } }
  let tar = ($archive.stdout | ^gzip -dc | complete)
  if $tar.exit_code != 0 { error make { msg: $"invalid gzip archive from ($url)" } }
  let source = ($tar.stdout | ^git get-tar-commit-id | complete)
  if $source.exit_code != 0 or ($source.stdout | str trim) != $commit {
    error make { msg: $"source archive does not match published commit ($commit)" }
  }
  $archive.stdout | hash sha256
}

def check-branch [repo: string, version: string, dry_run: bool] {
  let branch = $"bump-z3store-($version)"
  let title = $"z3store ($version)"
  let fields = "number,title,baseRefName,headRefName"
  let is_pr = { |pr|
    (($pr.number? | describe) == "int" and $pr.number > 0 and
      ($pr.title? | describe) == "string" and
      ($pr.baseRefName? | describe) == "string" and
      ($pr.headRefName? | describe) == "string")
  }

  let open_by_head = (
    ^gh pr list --repo $repo --state open --base main --head $branch --json $fields
    | complete
    | gh-list "gh pr list by head" $is_pr
    | where baseRefName == "main" and headRefName == $branch
  )
  if ($open_by_head | is-not-empty) {
    print $"bump PR already open on ($branch)"
    exit 0
  }

  let open_by_title = (
    ^gh pr list --repo $repo --state open --base main --search $"($title) in:title" --json $fields
    | complete
    | gh-list "gh pr list by title" $is_pr
    | where baseRefName == "main" and title == $title
  )
  if ($open_by_title | is-not-empty) {
    print $"PR already open for ($title)"
    exit 0
  }

  # An exact name alone never establishes ownership, even after a closed PR.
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
    let tip = ($existing_refs.0.object?.sha? | default "unknown")
    let message = $"preserving existing ($exact_ref) at ($tip)"
    if not $dry_run { error make { msg: $message } }
    print $"dry run only: ($message)"
  }
}

def main [
  --dry-run  # Verify the source and preview the bump without pushing or opening a PR.
] {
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
  $env.GH_TOKEN = $bump_token
  $env.HOMEBREW_GITHUB_API_TOKEN = $bump_token

  let expected = match $event_name {
    "repository_dispatch" => ($env.DISPATCH_COMMIT? | default "")
    "workflow_dispatch" => ($env.INPUT_COMMIT? | default "")
    "schedule" => ""
    _ => { error make { msg: $"unsupported GITHUB_EVENT_NAME '($event_name)'" } }
  }
  if $event_name != "schedule" and $expected !~ $commit_pattern {
    error make { msg: $"($event_name) requires a full 40-hex published commit SHA" }
  }

  let tag = match $event_name {
    "repository_dispatch" => {
      let dispatch_tag = ($env.DISPATCH_TAG? | default "")
      if ($dispatch_tag | str trim | is-empty) {
        error make { msg: "repository_dispatch payload missing required 'tag' field" }
      }
      if ($env.DISPATCH_VERSION? | default "" | str trim | is-empty) {
        error make { msg: "repository_dispatch payload missing required 'version' field" }
      }
      $dispatch_tag
    }
    "workflow_dispatch" if ($env.INPUT_TAG? | default "" | is-not-empty) => $env.INPUT_TAG
    _ => { livecheck-tag }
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

  let commit = (release-commit $tag $expected)
  check-branch $repo $version $dry_run
  if $event_name != "repository_dispatch" {
    verify-checksums $tag $commit
  }
  let url = $"https://github.com/($upstream)/archive/refs/tags/($tag).tar.gz"
  let digest = (archive-sha256 $url $commit)
  let flags = if $dry_run { ["--dry-run"] } else { [] }
  ^brew bump-formula-pr --no-browse --no-fork ...$flags --url $url --sha256 $digest $formula
}
