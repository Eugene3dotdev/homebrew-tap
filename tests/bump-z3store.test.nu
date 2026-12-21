# Stub-only behavior tests for scripts/bump-z3store.nu and .github/workflows/bump.yml.
# Run with Nu 0.108.0 (the version pinned in .github/workflows/bump.yml):
#   nu tests/bump-z3store.test.nu

let repo_root = ($env.FILE_PWD | path dirname)
let bump_script = ($repo_root | path join "scripts" "bump-z3store.nu")
let workflow_path = ($repo_root | path join ".github" "workflows" "bump.yml")
let nu_bin = $nu.current-exe
let nu_dir = ($nu_bin | path dirname)
let stub_root = (mktemp -d -p $repo_root ".bump-test-stubs.XXXXXXXX")
let stub_bin = ($stub_root | path join "bin")

const commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const other = "1111111111111111111111111111111111111111"
const existing_ref = '[{"ref":"refs/heads/bump-z3store-0.4.0","object":{"type":"commit","sha":"1111111111111111111111111111111111111111"}}]'

# Two blocks exercise the real gzip and git get-tar-commit-id readers. Git
# records a global PAX header (type g at offset 156) with a commit comment.
def archive [sha: string] {
  let header = ("g" | fill --alignment right --width 157 | fill --width 512)
  ($header + $"52 comment=($sha)\n") | fill --width 1024 | ^gzip -n -c
}

def expected-bump [version: string] {
  let url = $"https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v($version).tar.gz"
  let digest = (archive $commit | hash sha256)
  $"brew bump-formula-pr --no-browse --no-fork --url ($url) --sha256 ($digest) eugene3dotdev/tap/z3store"
}

def make-stubs [] {
  mkdir $stub_bin

  let brew_stub = ($stub_bin | path join "brew")
  let gh_stub = ($stub_bin | path join "gh")
  let curl_stub = ($stub_bin | path join "curl")
  archive $commit | save ($stub_root | path join "release.gz")
  archive $other | save ($stub_root | path join "moved.gz")

  let preamble = '#!/usr/bin/env nu
def respond [lookup: string, payload: string] {
  let fault = ($env.STUB_FAULT | from json)
  if $lookup in $fault.lookups {
    let stdout = ($fault.stdout? | default $payload)
    if $stdout != "" { print $stdout }
    if $fault.code != 0 { print -e $"stubbed ($lookup) failure" }
    exit $fault.code
  }
  print $payload
}
'
  let brew_src = $preamble + '
def --wrapped main [...args] {
  let log = ($env.STUB_LOG? | default "")
  if ($log | is-not-empty) {
    let record = {
      cmd: "brew"
      args: $args
      token: ($env.HOMEBREW_GITHUB_API_TOKEN? | default "")
    }
    $"($record | to json --raw)\n" | save --append $log
  }
  let sub = ($args | get -o 0 | default "")
  match $sub {
    "livecheck" => {
      let v = ($env.STUB_LIVECHECK_VERSION? | default "0.4.0")
      respond "livecheck" ([{ version: { latest: $v } }] | to json --raw)
    }
    "info" => {
      let v = ($env.STUB_CURRENT_VERSION? | default "0.3.1")
      respond "info" ({ formulae: [{ versions: { stable: $v } }] } | to json --raw)
    }
    "bump-formula-pr" => {
      respond "bump" "stubbed bump"
    }
    _ => {
      print -e $"unexpected brew subcommand: ($sub)"
      exit 2
    }
  }
}
'

  let gh_src = $preamble + '
def --wrapped main [...args] {
  let log = ($env.STUB_LOG? | default "")
  if ($log | is-not-empty) {
    let record = {
      cmd: "gh"
      args: $args
      token: ($env.GH_TOKEN? | default "")
    }
    $"($record | to json --raw)\n" | save --append $log
  }
  let sub = ($args | get -o 0 | default "")
  match $sub {
    "pr" => {
      if ($args | any { |a| $a == "--head" }) {
        respond "head" ($env.STUB_OPEN_PR_HEAD_JSON? | default "[]")
      } else {
        respond "title" ($env.STUB_OPEN_PR_TITLE_JSON? | default "[]")
      }
    }
    "api" => {
      let path = $args.1
      if $path =~ "^repos/Eugene3dotdev/z3store/releases/tags/" {
        let release = {
          tag_name: ($path | path basename)
          target_commitish: "main"
          draft: false
          prerelease: false
          published_at: "2026-12-01T00:00:00Z"
        }
        respond "release" ($release | to json --raw)
      } else if $path =~ "^repos/Eugene3dotdev/z3store/commits/refs/tags/" {
        respond "tag" ({sha: $env.STUB_TAG_COMMIT} | to json --raw)
      } else if $path =~ "/git/matching-refs/heads/" {
        respond "refs" $env.STUB_MATCHING_REFS_JSON
      } else {
        print -e $"unexpected gh api call: ($args)"
        exit 2
      }
    }
    "release" => {
      "fixture" | save (($args | last) | path join "SHA256SUMS")
      respond "download" "downloaded"
    }
    "attestation" => {
      if not ($args.2 | path exists) { exit 2 }
      respond "proof" "verified"
    }
    _ => {
      print -e $"unexpected gh subcommand: ($sub)"
      exit 2
    }
  }
}
'

  let curl_src = '#!/usr/bin/env nu
def --wrapped main [...args] {
  let record = {cmd: "curl", args: $args}
  $"($record | to json --raw)\n" | save --append $env.STUB_LOG
  open --raw $env.STUB_ARCHIVE | ^cat
  exit ($env.STUB_CURL_EXIT | into int)
}
'

  for path in [$brew_stub $gh_stub $curl_stub] {
    if ($path | path type) != null { error make { msg: $"stub path already exists: ($path)" } }
  }
  $brew_src | save $brew_stub
  $gh_src | save $gh_stub
  $curl_src | save $curl_stub
  ^chmod +x $brew_stub $gh_stub $curl_stub
}

def run-case [
  name: string
  extra_env: record
  argv: list = []
  --workflow
] {
  let log_file = ($stub_root | path join $"($name).jsonl")
  if ($log_file | path exists) {
    ^rm -f -- $log_file
  }

  let base_env = {
    PATH: [$stub_bin $nu_dir "/usr/bin" "/bin"]
    STUB_LOG: $log_file
    STUB_CURRENT_VERSION: "0.3.1"
    STUB_LIVECHECK_VERSION: "0.4.0"
    STUB_OPEN_PR_HEAD_JSON: "[]"
    STUB_OPEN_PR_TITLE_JSON: "[]"
    STUB_MATCHING_REFS_JSON: "[]"
    STUB_FAULT: '{"lookups":[]}'
    STUB_TAG_COMMIT: $commit
    STUB_ARCHIVE: ($stub_root | path join "release.gz")
    STUB_CURL_EXIT: "0"
    TMPDIR: $stub_root
    GITHUB_REPOSITORY: "Eugene3dotdev/homebrew-tap"
    GITHUB_EVENT_NAME: "repository_dispatch"
    HOMEBREW_TAP_BUMP_TOKEN: "stub-bump-token"
    HOMEBREW_GITHUB_API_TOKEN: "stale-setup-token"
    GH_TOKEN: "stale-gh-token"
    DISPATCH_TAG: ""
    DISPATCH_VERSION: ""
    DISPATCH_COMMIT: $commit
    INPUT_TAG: ""
    INPUT_COMMIT: $commit
    DRY_RUN: "false"
  }
  let merged = ($base_env | merge $extra_env)

  let res = (with-env $merged {
    if $workflow {
      let command = (open $workflow_path | get jobs.bump.steps | where name == "Bump formula" | first | get run)
      cd $repo_root
      ^$nu_bin -c $command | complete
    } else {
      ^$nu_bin $bump_script ...$argv | complete
    }
  })

  let calls = if ($log_file | path exists) {
    open --raw $log_file | lines | where { |l| $l | is-not-empty } | each { |l| $l | from json }
  } else {
    []
  }

  {
    name: $name
    exit_code: $res.exit_code
    stdout: $res.stdout
    stderr: $res.stderr
    calls: $calls
  }
}

def assert-true [cond: bool, msg: string] {
  if not $cond {
    error make { msg: $"ASSERTION FAILED: ($msg)" }
  }
}

def call-summary [calls: list] {
  $calls | each { |c| $"($c.cmd) ($c.args | str join ' ')" }
}

def check-failed-read [name: string, fault: record] {
  let first = $fault.lookups.0
  let event = if $first == "livecheck" { "schedule" } else { "repository_dispatch" }
  let result = (run-case $name {
    GITHUB_EVENT_NAME: $event
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
    STUB_FAULT: ($fault | to json --raw)
  })
  let calls = (call-summary $result.calls)
  assert-true ($result.exit_code != 0) $"($name) must fail closed, got: ($calls)"
  assert-true (not ($calls | any { |c| $c =~ 'DELETE|bump-formula-pr' })) $"($name) attempted a write: ($calls)"
  let expected = {livecheck: 1, info: 1, release: 2, tag: 3, head: 4, title: 5, refs: 6}
  assert-true (($calls | length) == ($expected | get $first)) $"($name) must stop at ($first): ($calls)"
  if $fault.code != 0 {
    assert-true ($result.stderr | str contains "failed with exit code 1") $"($name) must check status first: ($result.stderr)"
  }
  print $"PASS: ($name) stops before deleting or bumping"
}

def test-read-failures [] {
  for lookups in [[head] [title] [head title]] {
    check-failed-read $"stderr-($lookups | str join '-')" {lookups: $lookups, code: 1, stdout: ""}
  }
  check-failed-read "status-before-parse" {lookups: [head], code: 1, stdout: "["}
  check-failed-read "strict-json" {lookups: [head], code: 0, stdout: "[] # comment"}

  let invalid_fields = {
    release: '{"tag_name":"v0.4.0","draft":false,"prerelease":false,"published_at":null}'
    tag: '{"sha":"abc"}'
    head: '[{"number":false}]'
    title: '[{"number":42},{}]'
    refs: '[{"ref":"refs/heads/bump-z3store-0.4.0"},{"ref":null}]'
    info: '{"formulae":[{"versions":{"stable":"0.03.1"}}]}'
    livecheck: '[{"version":{"latest":1}}]'
  }
  for lookup in ($invalid_fields | columns) {
    # Omitting stdout preserves the successful payload, including the exact stale ref.
    check-failed-read $"nonzero-valid-json-($lookup)" {lookups: [$lookup], code: 1}
    let bad_payloads = {
      empty: ""
      malformed: "["
      null_value: "null"
      wrong_shape: (if $lookup in [info release tag] { "[]" } else { "{}" })
      bad_fields: ($invalid_fields | get $lookup)
    }
    for item in ($bad_payloads | transpose kind payload) {
      check-failed-read $"($item.kind)-($lookup)" {lookups: [$lookup], code: 0, stdout: $item.payload}
    }
  }
}

def test-stable-tags [] {
  # Exercise the formula's actual capture using regex syntax shared by Nu and Homebrew.
  let pattern = (open --raw ($repo_root | path join "Formula" "z3store.rb")
    | parse --regex '(?m)^\s*regex\(/(?<pattern>.+)/\)$'
    | get 0.pattern)
  let valid = ["v0.4.0" "v1.0.0" "v10.20.30"]
  let invalid = [
    "v1.0" "v1.0.0.1" "v0.04.0" "V0.4.0" "v0.4.0-rc.1"
    "v01.0.0" "v1.0.00" "0.4.0" "v1.2.3+build"
  ]
  for tag in ($valid | append $invalid) {
    let version = ($tag | str replace -r '^v' '')
    let captured = ($tag | parse --regex $pattern)
    if $tag in $valid {
      assert-true (($captured | get -o 0.capture0) == $version) $"livecheck must capture ($version) from ($tag)"
    } else {
      assert-true ($captured | is-empty) $"livecheck must reject ($tag)"
    }

    # Homebrew returns a bare version. Test an unexpected prefix in that field too.
    let latest = if $tag == "0.4.0" { "v0.4.0" } else { $version }
    let inputs = [
      { GITHUB_EVENT_NAME: "schedule", STUB_LIVECHECK_VERSION: $latest }
      { GITHUB_EVENT_NAME: "repository_dispatch", DISPATCH_TAG: $tag, DISPATCH_VERSION: $version }
      { GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: $tag }
    ]
    for input in $inputs {
      let name = $"($input.GITHUB_EVENT_NAME)-($tag)"
      let result = (run-case $name $input)
      let calls = (call-summary $result.calls)
      if $tag in $valid {
        assert-true ($result.exit_code == 0) $"($name) should succeed: ($result.stderr)"
        let bump = (expected-bump $version)
        assert-true (($calls | last) == $bump) $"($name) wrong bump: ($calls)"
      } else {
        assert-true ($result.exit_code != 0) $"($name) should fail: ($calls)"
        let expected = if $input.GITHUB_EVENT_NAME == "schedule" {
          ["brew livecheck --formula --json eugene3dotdev/tap/z3store"]
        } else { [] }
        assert-true ($calls == $expected) $"($name) must stop at tag validation: ($calls)"
      }
    }
    print $"PASS: livecheck, schedule, release dispatch and manual input agree for ($tag)"
  }

  for pair in [
    { current: "0.9.9", latest: "0.10.0" }
    { current: "1.0.9223372036854775808", latest: "1.0.9223372036854775809" }
  ] {
    let result = (run-case $"newer-($pair.latest)" {
      GITHUB_EVENT_NAME: "schedule"
      STUB_CURRENT_VERSION: $pair.current
      STUB_LIVECHECK_VERSION: $pair.latest
    })
    let calls = (call-summary $result.calls)
    assert-true ($result.exit_code == 0) $"version comparison failed: ($result.stderr)"
    assert-true (($calls | last) == (expected-bump $pair.latest)) $"expected a bump: ($calls)"
    print $"PASS: ($pair.latest) is newer than ($pair.current)"
  }
}

def assert-stopped [result: record] {
  let calls = (call-summary $result.calls)
  assert-true ($result.exit_code != 0) $"($result.name) must fail closed: ($calls)"
  assert-true (not ($calls | any {|c| $c =~ 'DELETE|POST|PUT|PATCH|bump-formula-pr' })) $"($result.name) attempted a write: ($calls)"
}

def test-publication [] {
  let dispatch = {DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0"}
  let manual = {GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: "v0.4.0"}
  let schedule = {GITHUB_EVENT_NAME: "schedule"}
  for item in [
    [name input];
    [missing-dispatch-commit ($dispatch | merge {DISPATCH_COMMIT: ""})]
    [short-dispatch-commit ($dispatch | merge {DISPATCH_COMMIT: "aaaaaaa"})]
    [wrong-dispatch-commit ($dispatch | merge {DISPATCH_COMMIT: $other})]
    [missing-manual-commit ($manual | merge {INPUT_COMMIT: ""})]
    [wrong-manual-commit ($manual | merge {INPUT_COMMIT: $other})]
    [moved-archive ($dispatch | merge {STUB_ARCHIVE: ($stub_root | path join "moved.gz")})]
    [bad-gzip ($dispatch | merge {STUB_ARCHIVE: $workflow_path})]
    [failed-source-download ($dispatch | merge {STUB_CURL_EXIT: "22"})]
  ] {
    let result = (run-case $item.name $item.input)
    assert-stopped $result
    print $"PASS: ($item.name) rejected without writes"
  }

  for failure in [release download proof] {
    let fault = {lookups: [$failure], code: 1}
    let name = if $failure == "release" { "unpublished-stable-tag" } else { $"failed-($failure)" }
    let result = (run-case $name ($schedule | merge {STUB_FAULT: ($fault | to json --raw)}))
    assert-stopped $result
    print $"PASS: ($name) stops scheduled bump"
  }

  let published = {tag_name: "v0.4.0", published_at: "2026-12-01T00:00:00Z", draft: false, prerelease: false}
  for change in [{draft: true} {prerelease: true} {tag_name: "v0.4.1"} {target_commitish: $other}] {
    let name = $"bad-release-($change | columns | first)"
    let fault = {lookups: [release], code: 0, stdout: ($published | merge $change | to json --raw)}
    let result = (run-case $name ($schedule | merge {STUB_FAULT: ($fault | to json --raw)}))
    assert-stopped $result
    print $"PASS: ($name) rejected"
  }

  let result = (run-case "published-stable-tag" $schedule)
  let calls = (call-summary $result.calls)
  assert-true ($result.exit_code == 0) $"published release should bump: ($result.stderr)"
  assert-true ("gh api repos/Eugene3dotdev/z3store/releases/tags/v0.4.0" in $calls) "must check Release publication"
  assert-true ("gh api repos/Eugene3dotdev/z3store/commits/refs/tags/v0.4.0" in $calls) "must peel the release tag"
  let proof = ($calls | where {|c| $c | str starts-with "gh attestation verify "} | first)
  assert-true ($proof | str ends-with $"--signer-workflow Eugene3dotdev/z3store/.github/workflows/release.yml --source-ref refs/tags/v0.4.0 --source-digest ($commit)") "attestation must bind signer, tag and commit"
  assert-true (($calls | last) == (expected-bump "0.4.0")) "published bump must use verified digest"
  let downloads = ($result.calls | where cmd == "curl" | each {|c| $c.args | last})
  assert-true ($downloads == ["https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.4.0.tar.gz"]) "must fetch the formula archive exactly once"
  assert-true (glob ($stub_root | path join "z3store-release.*") | is-empty) "release proof left scratch directories"
  print "PASS: published-stable-tag bumps only after verification"
}

def test-retries [] {
  let dispatch = {DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0"}
  let collision = ($dispatch | merge {STUB_MATCHING_REFS_JSON: $existing_ref})
  let foreign = (run-case "foreign-commits" $collision)
  assert-stopped $foreign
  assert-true ($foreign.stderr | str contains $other) "must preserve foreign commits even when bump would succeed"
  print "PASS: matching branch with foreign commits remains untouched"

  for mode in [direct workflow] {
    let name = $"manual-dry-run-($mode)"
    let input = ($collision | merge {GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: "v0.4.0", DRY_RUN: "true"})
    let result = if $mode == "direct" {
      run-case $name ($input | merge {DRY_RUN: "false"}) ["--dry-run"]
    } else {
      run-case $name $input --workflow
    }
    let calls = (call-summary $result.calls)
    assert-true ($result.exit_code == 0) $"($name) failed: ($result.stderr)"
    assert-true (not ($calls | any {|c| $c =~ 'DELETE|POST|PUT|PATCH' })) $"($name) must not write: ($calls)"
    let bumps = ($calls | where {|c| $c | str starts-with "brew bump-formula-pr "})
    let expected = (expected-bump "0.4.0" | str replace "--url" "--dry-run --url")
    assert-true ($bumps == [$expected]) $"($name) must preview exactly once: ($calls)"
    print $"PASS: ($name) performs zero writes"
  }

  for arg in ["--dry-rnu" "unexpected"] {
    let result = (run-case $"unsupported-($arg)" $dispatch [$arg])
    assert-stopped $result
    assert-true ($result.calls | is-empty) $"unexpected argument ($arg) must fail before any calls"
    print $"PASS: argument ($arg) rejected before work"
  }

  let hit = {number: 111, title: "z3store 0.4.0", headRefName: "notes", baseRefName: "main"}
  for change in [{title: "z3store 0.4.0 compatibility notes"} {baseRefName: "dev"}] {
    let name = if ($change.title? != null) { "misleading-title" } else { "wrong-base" }
    let input = ($dispatch | merge {STUB_OPEN_PR_TITLE_JSON: ([($hit | merge $change)] | to json --raw)})
    let result = (run-case $name $input)
    let calls = (call-summary $result.calls)
    assert-true ($result.exit_code == 0) $"($name) should bump: ($result.stderr)"
    let search = ($calls | where {|c| $c | str contains "--search"} | first)
    assert-true ($search | str contains "--json number,title,baseRefName,headRefName") "must fetch PR details"
    assert-true (($calls | last) == (expected-bump "0.4.0")) $"($name) suppressed a valid bump"
    print $"PASS: ($name) does not suppress a valid bump"
  }

  let failure = (run-case "bump-failure" ($dispatch | merge {STUB_FAULT: '{"lookups":["bump"],"code":37}'}))
  assert-true ($failure.exit_code == 37) $"bump exit code lost: ($failure.exit_code)"
  print "PASS: Homebrew failure reaches the caller"
}

def run-all [] {
  make-stubs

  # 1. repository_dispatch: neither tag nor version -> fail closed, no brew/gh
  let r1 = (run-case "dispatch-neither" {
    DISPATCH_TAG: ""
    DISPATCH_VERSION: ""
  })
  assert-true ($r1.exit_code != 0) $"dispatch-neither must fail closed, got exit ($r1.exit_code)"
  assert-true ($r1.stderr | str contains "missing required 'tag'") $"dispatch-neither stderr: ($r1.stderr)"
  assert-true (($r1.calls | length) == 0) $"dispatch-neither must invoke no stubs, got: (call-summary $r1.calls)"
  print "PASS: repository_dispatch with neither tag nor version fails closed"

  # 2. repository_dispatch: only tag -> fail closed, no brew/gh
  let r2 = (run-case "dispatch-only-tag" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: ""
  })
  assert-true ($r2.exit_code != 0) $"dispatch-only-tag must fail closed, got exit ($r2.exit_code)"
  assert-true ($r2.stderr | str contains "missing required 'version'") $"dispatch-only-tag stderr: ($r2.stderr)"
  assert-true (($r2.calls | length) == 0) $"dispatch-only-tag must invoke no stubs, got: (call-summary $r2.calls)"
  print "PASS: repository_dispatch with only tag fails closed"

  # 3. repository_dispatch: only version -> fail closed, no livecheck, no bump
  let r3 = (run-case "dispatch-only-version" {
    DISPATCH_TAG: ""
    DISPATCH_VERSION: "0.4.0"
  })
  assert-true ($r3.exit_code != 0) $"dispatch-only-version must fail closed, got exit ($r3.exit_code)"
  assert-true ($r3.stderr | str contains "missing required 'tag'") $"dispatch-only-version stderr: ($r3.stderr)"
  assert-true (($r3.calls | length) == 0) $"dispatch-only-version must invoke no stubs, got: (call-summary $r3.calls)"
  print "PASS: repository_dispatch with only version fails closed"

  # 4. repository_dispatch: both matching -> bumps without livecheck, uses HOMEBREW_TAP_BUMP_TOKEN
  let r4 = (run-case "dispatch-both-matching" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
  })
  assert-true ($r4.exit_code == 0) $"dispatch-both-matching must succeed, stderr: ($r4.stderr)"
  let s4 = (call-summary $r4.calls)
  assert-true (not ($s4 | any { |c| $c | str contains "livecheck" })) $"dispatch must not call livecheck: ($s4)"
  assert-true (($s4 | last) == (expected-bump "0.4.0")) $"expected bump call last, got: ($s4)"
  assert-true ($r4.calls | where cmd != "curl" | all { |c| $c.token == "stub-bump-token" }) $"all calls must use HOMEBREW_TAP_BUMP_TOKEN, got: ($r4.calls)"
  print "PASS: repository_dispatch with matching tag and version bumps using dedicated token"

  # 5. repository_dispatch: both mismatched -> fail closed, no brew/gh
  let r5 = (run-case "dispatch-both-mismatched" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.1"
  })
  assert-true ($r5.exit_code != 0) $"dispatch-both-mismatched must fail closed, got exit ($r5.exit_code)"
  assert-true ($r5.stderr | str contains "does not match") $"dispatch-both-mismatched stderr: ($r5.stderr)"
  assert-true (($r5.calls | length) == 0) $"dispatch-both-mismatched must invoke no stubs, got: (call-summary $r5.calls)"
  print "PASS: repository_dispatch with mismatched tag and version fails closed"

  # 6. repository_dispatch: prerelease tag even when version matches -> fail closed
  let r6 = (run-case "dispatch-prerelease" {
    DISPATCH_TAG: "v0.4.0-rc.1"
    DISPATCH_VERSION: "0.4.0-rc.1"
  })
  assert-true ($r6.exit_code != 0) "dispatch-prerelease must fail closed"
  assert-true ($r6.stderr | str contains "expected vX.Y.Z") $"dispatch-prerelease stderr: ($r6.stderr)"
  assert-true (($r6.calls | length) == 0) "dispatch-prerelease must invoke no stubs"
  print "PASS: repository_dispatch with prerelease tag fails closed"

  # 7. Missing HOMEBREW_TAP_BUMP_TOKEN -> fail closed with clear message
  let r7 = (run-case "missing-bump-token" {
    HOMEBREW_TAP_BUMP_TOKEN: ""
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
  })
  assert-true ($r7.exit_code != 0) "missing-bump-token must fail closed"
  assert-true ($r7.stderr | str contains "HOMEBREW_TAP_BUMP_TOKEN") $"missing token message must name secret, got: ($r7.stderr)"
  assert-true (($r7.calls | length) == 0) "missing-bump-token must invoke no stubs"
  print "PASS: missing HOMEBREW_TAP_BUMP_TOKEN fails closed with actionable message"

  # 8. Never delete or reuse a branch, even if a replacement would fail.
  let r8 = (run-case "foreign-tip-failed-bump" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: $existing_ref
    STUB_FAULT: '{"lookups":["bump"],"code":37}'
  })
  assert-stopped $r8
  assert-true ($r8.stderr | str contains "refs/heads/bump-z3store-0.4.0") "missing preserved ref"
  assert-true ($r8.stderr | str contains $other) "missing observed tip"
  print "PASS: foreign-tip-failed-bump preserves the existing ref and reports its SHA"

  # 9. Prefix-similar branch is NOT deleted
  let r9 = (run-case "prefix-branch-preserved" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0-other"}]'
  })
  assert-true ($r9.exit_code == 0) $"prefix-branch-preserved must succeed, stderr: ($r9.stderr)"
  let s9 = (call-summary $r9.calls)
  assert-true (not ($s9 | any { |c| $c | str contains "DELETE" })) $"must not delete non-exact prefix branch: ($s9)"
  assert-true (($s9 | last) | str starts-with "brew bump-formula-pr") $"must still bump: ($s9)"
  print "PASS: non-exact prefix branch is preserved"

  # 10. Open PR on bump branch -> exits 0, does not delete branch or bump
  let r10 = (run-case "open-pr-by-head" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_OPEN_PR_HEAD_JSON: '[{"number":42,"title":"Edited title","baseRefName":"main","headRefName":"bump-z3store-0.4.0"}]'
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
  })
  assert-true ($r10.exit_code == 0) $"open-pr-by-head must exit 0, stderr: ($r10.stderr)"
  let s10 = (call-summary $r10.calls)
  assert-true (not ($s10 | any { |c| $c | str contains "DELETE" })) $"must not delete branch with open PR: ($s10)"
  assert-true (not ($s10 | any { |c| $c | str contains "bump-formula-pr" })) $"must not bump when PR is open: ($s10)"
  print "PASS: open PR on bump branch skips without deleting branch or bumping"

  # 11. Open PR matched by title -> exits 0, does not delete branch or bump
  let r11t = (run-case "open-pr-by-title" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_OPEN_PR_TITLE_JSON: '[{"number":43,"title":"z3store 0.4.0","baseRefName":"main","headRefName":"release"}]'
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
  })
  assert-true ($r11t.exit_code == 0) $"open-pr-by-title must exit 0, stderr: ($r11t.stderr)"
  let s11t = (call-summary $r11t.calls)
  assert-true (not ($s11t | any { |c| $c | str contains "DELETE" })) $"must not delete branch when PR matches title: ($s11t)"
  assert-true (not ($s11t | any { |c| $c | str contains "bump-formula-pr" })) $"must not bump when PR matches title: ($s11t)"
  print "PASS: open PR matched by title skips without deleting branch or bumping"

  # 12. gh api matching-refs error -> fails closed, does not bump
  let r11 = (run-case "matching-refs-error" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_FAULT: '{"lookups":["refs"],"code":1,"stdout":""}'
  })
  assert-true ($r11.exit_code != 0) "matching-refs-error must fail closed"
  let s11 = (call-summary $r11.calls)
  assert-true (not ($s11 | any { |c| $c | str contains "bump-formula-pr" })) $"must not bump after gh api failure: ($s11)"
  print "PASS: gh api matching-refs error fails closed without bumping"

  # 13. Missing metadata is never permission to replace a branch.
  let unknown = (run-case "unknown-ref-tip" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
  })
  assert-stopped $unknown
  assert-true ($unknown.stderr | str contains "preserving existing") "ref with missing metadata must be preserved"
  print "PASS: missing branch tip stops the bump"

  # 14. workflow_dispatch with explicit tag bumps without calling livecheck
  let r12e = (run-case "workflow-dispatch-explicit-tag" {
    GITHUB_EVENT_NAME: "workflow_dispatch"
    INPUT_TAG: "v0.4.0"
  })
  assert-true ($r12e.exit_code == 0) $"workflow-dispatch-explicit-tag must succeed, stderr: ($r12e.stderr)"
  let s12e = (call-summary $r12e.calls)
  assert-true (not ($s12e | any { |c| $c | str contains "livecheck" })) $"explicit workflow_dispatch must not call livecheck: ($s12e)"
  assert-true (($s12e | last) | str starts-with "brew bump-formula-pr") $"explicit workflow_dispatch must bump: ($s12e)"
  print "PASS: workflow_dispatch with explicit tag bumps without livecheck"

  # 15. workflow_dispatch with blank tag asks livecheck and bumps when newer
  let r12 = (run-case "workflow-dispatch-blank" {
    GITHUB_EVENT_NAME: "workflow_dispatch"
    INPUT_TAG: ""
    STUB_LIVECHECK_VERSION: "0.4.0"
  })
  assert-true ($r12.exit_code == 0) $"workflow-dispatch-blank must succeed, stderr: ($r12.stderr)"
  let s12 = (call-summary $r12.calls)
  assert-true ($s12 | any { |c| $c | str contains "brew livecheck" }) $"workflow_dispatch blank must call livecheck: ($s12)"
  assert-true (($s12 | last) | str starts-with "brew bump-formula-pr") $"workflow_dispatch blank must bump: ($s12)"
  print "PASS: workflow_dispatch with blank tag falls back to livecheck"

  # 16. schedule when livecheck is not newer -> exits 0 without bump
  let r13 = (run-case "schedule-current" {
    GITHUB_EVENT_NAME: "schedule"
    STUB_LIVECHECK_VERSION: "0.3.1"
  })
  assert-true ($r13.exit_code == 0) $"schedule-current must exit 0, stderr: ($r13.stderr)"
  let s13 = (call-summary $r13.calls)
  assert-true (not ($s13 | any { |c| $c | str contains "bump-formula-pr" })) $"schedule-current must not bump: ($s13)"
  print "PASS: schedule exits 0 when formula is already current"

  # 17. Unknown GITHUB_EVENT_NAME -> fails closed
  let r14 = (run-case "unknown-event" {
    GITHUB_EVENT_NAME: "push"
  })
  assert-true ($r14.exit_code != 0) "unknown-event must fail closed"
  assert-true (($r14.calls | length) == 0) "unknown-event must invoke no stubs"
  print "PASS: unsupported GITHUB_EVENT_NAME fails closed"

  # 18. Workflow wiring check on .github/workflows/bump.yml
  let wf = (open $workflow_path)
  let job = $wf.jobs.bump
  assert-true (($job.permissions.contents? | default "") == "read") "job GITHUB_TOKEN contents permission must be read-only"
  assert-true (($job.permissions.pull-requests? | default "") == "") "job GITHUB_TOKEN must not request pull-requests write"
  let bump_step = ($job.steps | where name == "Bump formula" | first)
  assert-true ($bump_step.run | str contains "scripts/bump-z3store.nu") "Bump formula step must invoke scripts/bump-z3store.nu"
  assert-true (($bump_step.env.HOMEBREW_TAP_BUMP_TOKEN? | default "") == '${{ secrets.HOMEBREW_TAP_BUMP_TOKEN }}') "Bump formula step must pass HOMEBREW_TAP_BUMP_TOKEN secret"
  assert-true (($bump_step.env.DISPATCH_TAG? | default "") == '${{ github.event.client_payload.tag }}') "Bump formula step must pass DISPATCH_TAG"
  assert-true (($bump_step.env.DISPATCH_VERSION? | default "") == '${{ github.event.client_payload.version }}') "Bump formula step must pass DISPATCH_VERSION"
  assert-true ($bump_step.env.DISPATCH_COMMIT == '${{ github.event.client_payload.commit }}') "forward the published commit"
  assert-true ($bump_step.env.INPUT_COMMIT == '${{ inputs.commit }}') "forward the manual commit"
  assert-true ($bump_step.env.DRY_RUN == '${{ inputs.dry_run }}') "forward the manual dry run"
  assert-true $wf.on.workflow_dispatch.inputs.commit.required "manual dispatch requires the published commit"
  assert-true ($wf.on.workflow_dispatch.inputs.dry_run.type == "boolean") "dry_run must be boolean"
  for step in ($job.steps | where { |s| ($s.uses? | default "") | is-not-empty }) {
    assert-true ($step.uses =~ '@[0-9a-f]{40}$') $"action must be pinned to 40-hex SHA: ($step.uses)"
  }
  print "PASS: .github/workflows/bump.yml wiring and least-privilege checks"

  # 19. Write-token scoping: HOMEBREW_TAP_BUMP_TOKEN appears ONLY in Bump formula step env
  let secret_name = "HOMEBREW_TAP_BUMP_TOKEN"
  let secret_expr = '${{ secrets.HOMEBREW_TAP_BUMP_TOKEN }}'
  let wf_env_json = ($wf.env? | default {} | to json --raw)
  assert-true (not ($wf_env_json | str contains $secret_name)) $"workflow-level env must not reference ($secret_name): ($wf_env_json)"

  for job_entry in ($wf.jobs | transpose job_id job_def) {
    let job_env_json = ($job_entry.job_def.env? | default {} | to json --raw)
    assert-true (not ($job_env_json | str contains $secret_name)) $"job ($job_entry.job_id) env must not reference ($secret_name): ($job_env_json)"

    for step in ($job_entry.job_def.steps? | default []) {
      let step_name = ($step.name? | default "<unnamed>")
      let step_with = ($step.with? | default {})
      let step_with_json = ($step_with | to json --raw)
      let step_token_input = ($step_with.token? | default "" | into string)
      assert-true (not ($step_token_input | str contains $secret_name)) $"step ($step_name) must not pass ($secret_name) in with.token"
      assert-true (not ($step_with_json | str contains $secret_name)) $"step ($step_name) with must not reference ($secret_name): ($step_with_json)"

      if $step_name == "Bump formula" {
        let step_env = ($step.env? | default {})
        assert-true (($step_env.HOMEBREW_TAP_BUMP_TOKEN? | default "") == $secret_expr) "Bump formula step env must set HOMEBREW_TAP_BUMP_TOKEN from secret"
        assert-true (($step_env.HOMEBREW_GITHUB_API_TOKEN? | default "") == $secret_expr) "Bump formula step env must set HOMEBREW_GITHUB_API_TOKEN from secret"
        assert-true (($step_env.GH_TOKEN? | default "") == $secret_expr) "Bump formula step env must set GH_TOKEN from secret"
        let step_without_env_json = ($step | reject -o env | to json --raw)
        assert-true (not ($step_without_env_json | str contains $secret_name)) $"Bump formula step may reference ($secret_name) only in env: ($step_without_env_json)"
      } else {
        let step_json = ($step | to json --raw)
        assert-true (not ($step_json | str contains $secret_name)) $"non-bump step ($step_name) must not reference ($secret_name): ($step_json)"
      }
    }
  }

  let setup_step = ($job.steps | where { |s| ($s.uses? | default "") | str starts-with "Homebrew/actions/setup-homebrew@" } | first)
  let setup_with = ($setup_step.with? | default {})
  assert-true (($setup_with.token? | default "") == "") "Set up Homebrew must not set with.token"
  assert-true (($setup_with.brew-gh-api-token? | default "") == "") "Set up Homebrew must not set with.brew-gh-api-token"
  print "PASS: write-token secret is scoped strictly to Bump formula step env"

  # 20. mise-action step explicitly pins mise version and keeps Nu 0.108.0 pin
  let mise_steps = ($job.steps | where { |s| ($s.uses? | default "") | str starts-with "jdx/mise-action@" })
  assert-true (($mise_steps | length) == 1) $"expected exactly 1 jdx/mise-action step, got ($mise_steps | length)"
  let mise_step = ($mise_steps | first)
  let mise_with = ($mise_step.with? | default {})
  let mise_version = ($mise_with.version? | default "" | into string)
  assert-true ($mise_version =~ '^\d+\.\d+\.\d+$') $"jdx/mise-action must pin an explicit mise version YYYY.M.P, got: '($mise_version)'"
  let mise_toml = ($mise_with.mise_toml? | default "" | into string)
  assert-true ($mise_toml | str contains 'nu = "0.108.0"') $"jdx/mise-action must keep Nu 0.108.0 pin, got: ($mise_toml)"
  print $"PASS: jdx/mise-action explicitly pins mise ($mise_version) and Nu 0.108.0"

  # 21. Missing secret with all step-level token env vars empty fails closed with clear message
  let r21 = (run-case "missing-bump-token-all-empty" {
    HOMEBREW_TAP_BUMP_TOKEN: ""
    HOMEBREW_GITHUB_API_TOKEN: ""
    GH_TOKEN: ""
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
  })
  assert-true ($r21.exit_code != 0) "missing-bump-token-all-empty must fail closed"
  assert-true ($r21.stderr | str contains "HOMEBREW_TAP_BUMP_TOKEN") $"missing token message must name secret, got: ($r21.stderr)"
  assert-true (($r21.calls | length) == 0) "missing-bump-token-all-empty must invoke no stubs"
  print "PASS: missing secret with empty step env vars fails closed with actionable message"

  test-publication
  test-retries
  test-read-failures
  test-stable-tags
}

try {
  run-all
  ^rm -rf -- $stub_root
  print "ALL 106 TESTS PASSED"
} catch { |err|
  if ($stub_root | path exists) {
    ^rm -rf -- $stub_root
  }
  error make { msg: $err.msg }
}
