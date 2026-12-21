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

def make-stubs [] {
  mkdir $stub_bin

  let brew_stub = ($stub_bin | path join "brew")
  let gh_stub = ($stub_bin | path join "gh")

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
      print "https://github.com/Eugene3dotdev/homebrew-tap/pull/999"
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
      if ($args | any { |a| $a == "DELETE" }) {
        let code = ($env.STUB_DELETE_REF_EXIT? | default "0" | into int)
        if $code != 0 {
          print -e "stubbed gh api DELETE failure"
          exit $code
        }
      } else {
        respond "refs" ($env.STUB_MATCHING_REFS_JSON? | default "[]")
      }
    }
    _ => {
      print -e $"unexpected gh subcommand: ($sub)"
      exit 2
    }
  }
}
'

  for path in [$brew_stub $gh_stub] {
    if ($path | path type) != null { error make { msg: $"stub path already exists: ($path)" } }
  }
  $brew_src | save $brew_stub
  $gh_src | save $gh_stub
  ^chmod +x $brew_stub $gh_stub
}

def run-case [
  name: string
  extra_env: record
] {
  let log_file = ($stub_root | path join $"($name).jsonl")
  if ($log_file | path exists) {
    rm -f $log_file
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
    STUB_DELETE_REF_EXIT: "0"
    GITHUB_REPOSITORY: "Eugene3dotdev/homebrew-tap"
    GITHUB_EVENT_NAME: "repository_dispatch"
    HOMEBREW_TAP_BUMP_TOKEN: "stub-bump-token"
    HOMEBREW_GITHUB_API_TOKEN: "stale-setup-token"
    GH_TOKEN: "stale-gh-token"
    DISPATCH_TAG: ""
    DISPATCH_VERSION: ""
    INPUT_TAG: ""
  }
  let merged = ($base_env | merge $extra_env)

  let res = (with-env $merged {
    do { ^$nu_bin $bump_script } | complete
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
  let expected = {livecheck: 1, info: 1, head: 2, title: 3, refs: 4}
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
      wrong_shape: (if $lookup == "info" { "[]" } else { "{}" })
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
        let bump = $"brew bump-formula-pr --no-browse --no-fork --version ($version) eugene3dotdev/tap/z3store"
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
    assert-true (($calls | last) | str contains $"--version ($pair.latest) ") $"expected a bump: ($calls)"
    print $"PASS: ($pair.latest) is newer than ($pair.current)"
  }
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
  assert-true (($s4 | last) == "brew bump-formula-pr --no-browse --no-fork --version 0.4.0 eugene3dotdev/tap/z3store") $"expected bump call last, got: ($s4)"
  assert-true ($r4.calls | all { |c| $c.token == "stub-bump-token" }) $"all calls must use HOMEBREW_TAP_BUMP_TOKEN, got: ($r4.calls)"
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

  # 8. Retry with leftover bump-z3store-0.4.0 branch and no open PR -> deletes ref before bumping
  let r8 = (run-case "retry-orphaned-branch" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
  })
  assert-true ($r8.exit_code == 0) $"retry-orphaned-branch must succeed, stderr: ($r8.stderr)"
  let s8 = (call-summary $r8.calls)
  let del_idx = ($s8 | enumerate | where { |e| $e.item == "gh api --method DELETE repos/Eugene3dotdev/homebrew-tap/git/refs/heads/bump-z3store-0.4.0" } | get -o 0.index)
  let bump_idx = ($s8 | enumerate | where { |e| $e.item | str starts-with "brew bump-formula-pr" } | get -o 0.index)
  assert-true ($del_idx != null) $"expected DELETE of orphaned ref, got: ($s8)"
  assert-true ($bump_idx != null) $"expected bump-formula-pr call, got: ($s8)"
  assert-true ($del_idx < $bump_idx) $"orphaned ref DELETE must precede bump-formula-pr, got: ($s8)"
  print "PASS: retry deletes orphaned bump-z3store-<version> branch before bumping"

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
    STUB_OPEN_PR_HEAD_JSON: '[{"number":42}]'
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
    STUB_OPEN_PR_TITLE_JSON: '[{"number":43}]'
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

  # 13. gh api DELETE error on orphaned branch -> fails closed, does not bump
  let r11d = (run-case "delete-ref-error" {
    DISPATCH_TAG: "v0.4.0"
    DISPATCH_VERSION: "0.4.0"
    STUB_MATCHING_REFS_JSON: '[{"ref":"refs/heads/bump-z3store-0.4.0"}]'
    STUB_DELETE_REF_EXIT: "1"
  })
  assert-true ($r11d.exit_code != 0) "delete-ref-error must fail closed"
  let s11d = (call-summary $r11d.calls)
  assert-true (not ($s11d | any { |c| $c | str contains "bump-formula-pr" })) $"must not bump after gh api DELETE failure: ($s11d)"
  print "PASS: gh api DELETE error on orphaned branch fails closed without bumping"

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

  test-read-failures
  test-stable-tags
}

try {
  run-all
  rm -rf $stub_root
  print "ALL 70 TESTS PASSED"
} catch { |err|
  if ($stub_root | path exists) {
    rm -rf $stub_root
  }
  error make { msg: $err.msg }
}
