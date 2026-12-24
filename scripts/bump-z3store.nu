# Bump Formula/z3store.rb via `brew bump-formula-pr`.
# Runs under Nu 0.108.0 (pinned in .github/workflows/bump.yml).

const upstream = "Eugene3dotdev/z3store"
const tap = "Eugene3dotdev/homebrew-tap"
const commit_pattern = '\A[0-9a-f]{40}\z'
const formula = "eugene3dotdev/tap/z3store"
const stable_version = '\A(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\z'
# Bound every anonymous read and connect directly, whatever the caller's proxy.
const curl_limits = [
  "--connect-timeout" "30" "--max-time" "120" "--max-redirs" "10" "--noproxy" "*"
]

# A tool may already have shortened, encoded or folded a credential. Never
# copy arbitrary failure text or failed stdout into a workflow diagnostic.
def failure-message [source: string, result: record] {
  let binary = ($result.stderr | describe) == "binary"
  let detail = if $binary { $result.stderr | decode utf-8 } else { $result.stderr }
  let reasons = [
    'HTTP [45][0-9]{2}(?: forbidden)?' '503 Service Unavailable' 'returned error: [45][0-9]{2}'
    'source digest mismatch' 'could not resolve host' 'connection timed out'
    'pull requests (?:are|might be) duplicates' 'Duplicate PRs must not be opened'
  ]
  # Discard even a split header name and its continuations before extracting
  # the reason. A credential can itself contain a plausible HTTP status.
  let header = ('(?i)' + ("authorization:" | split chars | str join '\s*') + '[^\r\n]*(?:\r?\n[ \t]+[^\r\n]*)*')
  # A malformed percent escape can end immediately before a status. Match
  # that boundary without decoding or copying the escape into the message.
  let reason = ($detail | str replace --all "\t" " " | ansi strip
    | str replace --all --regex $header " "
    | parse --regex ('(?i)(?:\b|%[0-9a-f]{1,2})(?<reason>' + ($reasons | str join '|') + ')\b')
    | get -o 0.reason | default "")
  let label = if $binary { "[non-utf8 stderr]" } else { "" }
  $"($source) failed with exit code ($result.exit_code) ($reason) ($label) [redacted]"
}

# Check the entire diagnostic before truncation. A line break can split even
# the first few characters of a credential or a percent escape.
export def safe-output [secrets: list] {
  let output = $in
  if ($output | describe) != "string" { return "[redacted]" }
  let text = ($output | ansi strip)
  let scheme = '(?i)(?:github_pat_|gh[pousr]_)'
  # Match each nonempty line of an opaque secret. Use the body of structured
  # tokens so the common "githu" prefix never masks a GitHub URL.
  let fragments = ($secrets | compact | each {|s| $s | lines } | flatten
    | each {|line|
      let body = ($line | str replace -ar '[\s\p{C}]+' '' | str replace -r ('^' + $scheme) '')
      [($body | str substring -g 0..<5) ($body | str substring -g (-25)..)]
    } | flatten | where {|s| $s != "" })
  mut probe = $text
  for depth in 0..4 {
    let joined = ($probe | str replace -ar '[\s\p{C}]+' '')
    if $joined =~ $scheme or $joined =~ '(?i)authorization:' or (
      $fragments | any {|s| $joined | str contains $s }
    ) { return "[redacted]" }
    if $joined !~ '%[0-9a-fA-F]{2}' { break }
    if $depth == 4 { return "[redacted]" }
    let decoded = try { $joined | url decode } catch { null }
    if $decoded == null { return "[redacted]" }
    $probe = $decoded
  }
  # Preserve U+200D in joined emoji and cut only at a grapheme boundary.
  $text | str replace -ar '[[\p{C}&&[^\u{200D}]]\s\u{FFFD}]+' ' ' | str trim | str substring -g 0..<512
}

# Validate a whole whitespace-delimited token. Reserve quotes and brackets
# for matched display pairs, even around a query or fragment.
def tap-pr [stdout: string] {
  let component = '(?:[A-Za-z0-9._~!$&*+,;=:@/?-]|%[0-9A-Fa-f]{2})*'
  let pattern = (r#'\A(?<left>[(<"'`\[]?)'#
    + 'https://(?i:github\.com/' + $tap + ')/pull/(?<number>[1-9][0-9]*)'
    + '(?:/(?:files|commits|checks))?'
    + '(?:\?' + $component + ')?(?:#' + $component + ')?'
    + r#'(?<right>[)>"'`\]]?)[.,;:!]*\z'#)

  # Collapse complete Markdown links to (URL) before splitting labels on
  # spaces. Keep surrounding text attached for the whole-token check.
  let markdown = '(\A| )\[[^\[\]]+\]\((?:<([^<>() ]+)>|([^<>() ]+))\)'
  let number = ($stdout | str replace -ar '\s+' ' ' | ansi strip
    | str replace -ar $markdown '${1}(${2}${3})' | split row ' '
    | parse --regex $pattern
    | where {|m| ($m.left + $m.right) in ['' '()' '<>' '""' "''" '``' '[]'] }
    | get -o 0.number)
  if $number != null { $"https://github.com/($tap)/pull/($number)" }
}

# Homebrew may print arbitrary text, including transformed credentials. Only
# the canonical tap PR link can contribute to the verified source summary.
def bump-summary [source: record, stdout: any, dry_run: bool] {
  let fields = {formula: $formula, url: $source.url, sha256: $source.digest}
  if $dry_run { return ({dry-run: true} | merge $fields) }
  if ($stdout | describe) == "string" {
    let pr = (tap-pr $stdout)
    if $pr != null {
      return ($fields | insert pr $pr)
    }
  }
  $fields
}

# Nu 0.108 can pass stdout down a pipeline even when the command failed.
def checked [source: string] {
  let result = $in
  if $result.exit_code != 0 {
    error make { msg: (failure-message $source $result) }
  }
  $result.stdout
}

def strict-json [source: string] {
  let stdout = $in
  try {
    $stdout | from json --strict
  } catch {
    error make { msg: $"invalid JSON from ($source)" }
  }
}

def checked-json [source: string] {
  let stdout = ($in | checked $source)
  $stdout | strict-json $source
}

def public-get [url: string] {
  ^curl -q --fail --silent --show-error --location --proto "=https" ...$curl_limits $url | complete
}

def upstream-json [path: string, source: string] {
  public-get $"https://api.github.com/repos/($upstream)/($path)" | checked-json $source
}

def gh-list [source: string, valid: closure] {
  let rows = ($in | checked-json $source)
  # A wrong nested type can raise inside the predicate. Report it by source.
  let ok = try { ($rows | describe --detailed).type == "list" and ($rows | all $valid) } catch { false }
  if not $ok {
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

# GitHub can return either an inline bundle or a temporary link to a Snappy
# blob. Use only its numeric ID to download JSON from the repository itself.
def attestation-bundle [entry: record] {
  if $entry.bundle? != null { return $entry.bundle }
  let id = ($entry.bundle_url? | default "" | split row "?" | first
    | parse --regex '/(?<id>[0-9]+)\.json\.sn\z' | get -o 0.id)
  if $id == null { error make { msg: "missing attestation bundle or ID" } }
  public-get $"https://github.com/($upstream)/attestations/($id)/download"
    | checked-json "attestation bundle"
}

# Ignore stored hosts, credentials and socket overrides. Clean up before a
# caller can exit early, including when a matching PR is already open.
def with-gh-config [command: closure] {
  let dir = (mktemp -d -t "z3store-gh.XXXXXXXX")
  let result = try {
    with-env {GH_CONFIG_DIR: $dir} { do $command }
  } catch {|err|
    rm --permanent -rf $dir
    error make { msg: $err.msg }
  }
  rm --permanent -rf $dir
  $result
}

# A Release's target_commitish can be a branch name. Verify the published
# assets against the peeled commit even when upstream sent the dispatch.
def verify-checksums [tag: string, commit: string] {
  let dir = (mktemp -d -t "z3store-release.XXXXXXXX")
  try {
    let sums = ($dir | path join "SHA256SUMS")
    let bundles = ($dir | path join "bundles.jsonl")
    public-get $"https://github.com/($upstream)/releases/download/($tag)/SHA256SUMS"
      | checked $"SHA256SUMS for ($tag)" | save --raw $sums
    let digest = (open --raw $sums | hash sha256)
    let response = (upstream-json $"attestations/sha256:($digest)?predicate_type=provenance" "attestation lookup")
    let entries = $response.attestations?
    if ($entries | describe --detailed).type != "list" or ($entries | is-empty) {
      error make { msg: $"no provenance attestations for ($tag)" }
    }
    for entry in $entries {
      if ($entry | describe --detailed).type != "record" or (
        ($entry.bundle_url? | default "" | describe) != "string"
      ) {
        error make { msg: "invalid attestation entry" }
      }
      let bundle = (attestation-bundle $entry)
      if ($bundle | describe --detailed).type != "record" {
        error make { msg: "invalid attestation bundle" }
      }
      $"($bundle | to json --raw)\n" | save --append $bundles
    }
    with-gh-config {
      (^gh attestation verify $sums --bundle $bundles
        --repo $upstream --signer-workflow $"($upstream)/.github/workflows/release.yml"
        --source-ref $"refs/tags/($tag)" --source-digest $commit
        | complete)
    } | checked $"checksum verification for ($tag) at ($commit)" | ignore
  } catch {|err|
    ^rm -rf -- $dir
    error make { msg: $err.msg }
  }
  ^rm -rf -- $dir
}

def published-at [date: any] {
  if ($date | describe) != "string" or $date !~ '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-5][0-9](?:\.[0-9]+)?(?:Z|\+00:00)\z' {
    return false
  }
  # Older Nu can substitute today's date for an impossible calendar day.
  let parsed = try { $date | into datetime --format "%+" | format date "%Y-%m-%dT%H:%M:%S" } catch { return false }
  $parsed == ($date | str substring 0..<19)
}

def published-release [tag: string, discovery: bool] {
  # Git tags can precede publication. Read curl's final HTTP status separately
  # from the body, and check transport success before interpreting either.
  let url = $"https://api.github.com/repos/($upstream)/releases/tags/($tag)"
  let stdout = (^curl -q --silent --show-error --proto "=https" --write-out "\\n%{http_code}" ...$curl_limits $url
    | complete | checked "GitHub Release")
  let response = ($stdout
    | parse --regex '(?s)\A(?<body>.*)\n(?<status>[0-9]{3})\z' | get -o 0)
  if $response == null { error make { msg: "invalid GitHub Release response" } }
  if $response.status != "200" {
    if $discovery and $response.status == "404" {
      let missing = ($response.body | strict-json "GitHub Release")
      if $missing.message? == "Not Found" and ("status" not-in $missing or $missing.status == "404") { return null }
    }
    error make { msg: $"GitHub Release lookup failed with HTTP ($response.status)" }
  }
  let release = ($response.body | strict-json "GitHub Release")
  match $release {
    {tag_name: $name, draft: $draft, prerelease: $pre, published_at: $date} if (
      $name == $tag and ($draft | describe) == "bool" and ($pre | describe) == "bool"
    ) => {
      let published = (published-at $date)
      if not $draft and not $pre and $published { return $release }
      if $discovery and ($draft or $pre) and ($published or ($draft and $date == null)) { return null }
    }
  }
  error make { msg: $"expected a published stable GitHub Release for ($tag)" }
}

def release-commit [tag: string, expected: string, release: record] {
  # The commits endpoint peels annotated tags, just as the publisher does.
  let named = (upstream-json $"commits/refs/tags/($tag)" "tag commit")
  let commit = ($named.sha? | default "")
  if ($commit | describe) != "string" or $commit !~ $commit_pattern {
    error make { msg: $"invalid commit for ($tag)" }
  }
  if $expected != "" and $commit != $expected {
    error make { msg: $"($tag) names ($commit), expected published commit ($expected)" }
  }
  let target = ($release.target_commitish? | default "")
  if $target =~ ('(?i)' + $commit_pattern) and ($target | decode hex) != ($commit | decode hex) {
    error make { msg: $"Release target ($target) differs from ($tag) at ($commit)" }
  }
  $commit
}

def archive-sha256 [url: string, commit: string] {
  # Hash the same bytes whose Git archive header we inspected. A later tag
  # move must cause a checksum failure, never a new digest for different code.
  let archive = (public-get $url | checked $"fetch ($url)")
  let tar = ($archive | ^gzip -dc | complete | checked "archive decompression")
  let source = ($tar | ^git get-tar-commit-id | complete | checked "archive commit lookup")
  if ($source | str trim) != $commit {
    error make { msg: $"source archive does not match published commit ($commit)" }
  }
  $archive | hash sha256
}

def check-branch [version: string, dry_run: bool] {
  let branch = $"bump-z3store-($version)"
  let title = $"z3store ($version)"
  let is_pr = { |pr|
    (($pr.number? | describe) == "int" and $pr.number > 0 and
      ($pr.title? | describe) == "string" and
      ($pr.base?.ref? | describe) == "string" and
      ($pr.head?.ref? | describe) == "string" and
      ("repo" in $pr.head) and
      ($pr.head.repo == null or ($pr.head.repo.full_name? | describe) == "string"))
  }

  let pages = (
    with-gh-config {
      ^gh api $"repos/($tap)/pulls?state=open&base=main&per_page=100" --hostname github.com --paginate --slurp | complete
    }
    | gh-list "open pull requests" {|page|
      ($page | describe --detailed).type == "list" and ($page | all $is_pr)
    }
  )
  if ($pages | is-empty) { error make { msg: "missing pull request page" } }
  # Anyone can open a fork PR with this title. Only a branch in the tap itself
  # can mark the bump as already open. GitHub names ignore case.
  for pr in ($pages | flatten) {
    let repo = ($pr.head.repo?.full_name? | default "")
    if $pr.base.ref != "main" or $repo !~ ('(?i)\A' + $tap + '\z') { continue }
    if $pr.title == $title or $pr.head.ref == $branch {
      print $"PR already open for ($title)"
      exit 0
    }
  }

  # An exact name alone never establishes ownership, even after a closed PR.
  let exact_ref = $"refs/heads/($branch)"
  let existing_refs = (
    with-gh-config {
      ^gh api $"repos/($tap)/git/matching-refs/heads/($branch)" --hostname github.com | complete
    }
    | gh-list "gh api matching-refs" { |entry|
      let object = $entry.object?
      (($entry.ref? | describe) == "string" and ($entry.ref | str starts-with $exact_ref) and
        ($object | describe --detailed).type in ["nothing" "record"] and
        ($object.sha? == null or (($object.sha | describe) == "string" and $object.sha =~ $commit_pattern)))
    }
    | where ref == $exact_ref
  )
  if not $dry_run and ($existing_refs | is-not-empty) {
    let tip = ($existing_refs.0.object?.sha? | default "unknown")
    error make { msg: $"preserving existing ($exact_ref) at ($tip)" }
  }
}

def prepare-bump [tap_auth: record, dry_run: bool] {
  let event_name = ($env.GITHUB_EVENT_NAME? | default "")

  let expected = match $event_name {
    "repository_dispatch" => ($env.DISPATCH_COMMIT? | default "")
    "workflow_dispatch" => ($env.INPUT_COMMIT? | default "")
    "schedule" => ""
    _ => { error make { msg: $"unsupported GITHUB_EVENT_NAME '($event_name)'" } }
  }
  if $event_name != "schedule" and $expected !~ $commit_pattern {
    error make { msg: $"($event_name) requires a full 40-hex published commit SHA" }
  }

  let requested = match $event_name {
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
    "workflow_dispatch" => ($env.INPUT_TAG? | default "")
    "schedule" => ""
  }

  let discovery = $requested == ""
  let tag = if $discovery { livecheck-tag } else { $requested }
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
  # Explicit tags assert publication even when a retry cannot advance the tap.
  let upgrade = (newer $version $current)
  let commit = if $upgrade or not $discovery {
    let release = (published-release $tag $discovery)
    if $release == null {
      # Surface repeated deferrals on the run page. Stdout stays JSON.
      print -e $"::warning title=z3store release pending::($tag) has no published stable release; the weekly schedule will retry"
      print ({formula: $formula, tag: $tag, status: "release-pending", retry: "next-run"} | to json --raw)
      exit 0
    }
    release-commit $tag $expected $release
  }
  if not $upgrade {
    print $"z3store ($current) is current; ($tag) is not newer"
    exit 0
  }

  with-env $tap_auth { check-branch $version $dry_run }
  verify-checksums $tag $commit
  let url = $"https://github.com/($upstream)/archive/refs/tags/($tag).tar.gz"
  {url: $url, digest: (archive-sha256 $url $commit)}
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
  if $env.GITHUB_REPOSITORY? != $tap {
    error make { msg: $"expected GITHUB_REPOSITORY to be ($tap)" }
  }

  # Even subprocesses that ignore the tap secret should never inherit it.
  let secrets = [
    $bump_token $env.GH_TOKEN? $env.GITHUB_TOKEN? $env.HOMEBREW_GITHUB_API_TOKEN? $env.Z3STORE_READ_TOKEN?
    $env.GH_ENTERPRISE_TOKEN? $env.GITHUB_ENTERPRISE_TOKEN?
  ]
  hide-env -i HOMEBREW_TAP_BUMP_TOKEN GH_TOKEN GITHUB_TOKEN HOMEBREW_GITHUB_API_TOKEN Z3STORE_READ_TOKEN
  hide-env -i GH_HOST GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN
  # curl, gh and brew honor these, so a proxy could receive tap credentials.
  hide-env -i HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
  let tap_auth = {GH_TOKEN: $bump_token, HOMEBREW_GITHUB_API_TOKEN: $bump_token}
  try {
    let source = (prepare-bump $tap_auth $dry_run)
    let flags = if $dry_run { ["--dry-run"] } else { [] }
    # bump.yml updates only the tap. Refresh the separately pinned core draft at submission.
    # check-branch owns duplicate detection. Homebrew 7.0.22 only warns about
    # duplicate PRs in a third-party tap. failure-message still names that
    # error in case another version stops the bump.
    let bump = (with-env $tap_auth {
      ^brew bump-formula-pr --no-browse --no-fork ...$flags --url $source.url --sha256 $source.digest $formula
        | complete
    })
    if $bump.exit_code != 0 {
      print -e (failure-message "brew bump-formula-pr" $bump | safe-output $secrets)
      exit $bump.exit_code
    }
    bump-summary $source $bump.stdout $dry_run | to json --raw
  } catch {|err|
    print -e ($err.msg | safe-output $secrets)
    exit 1
  }
}
