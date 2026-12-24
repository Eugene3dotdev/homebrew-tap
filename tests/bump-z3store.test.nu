# Stub-only behavior tests for scripts/bump-z3store.nu and .github/workflows/bump.yml.
# Run with Nu 0.108.0 (the version pinned in .github/workflows/bump.yml):
#   nu tests/bump-z3store.test.nu
# Scratch files go under TMPDIR, which must allow executable stubs.

let repo_root = ($env.FILE_PWD | path dirname)
let bump_script = ($repo_root | path join "scripts" "bump-z3store.nu")
let workflow_path = ($repo_root | path join ".github" "workflows" "bump.yml")
let nu_bin = $nu.current-exe
let nu_dir = ($nu_bin | path dirname)
let stub_root = (mktemp -d -t "z3store-bump-test.XXXXXXXX" | path expand)
let stub_bin = ($stub_root | path join "bin")

const tap_formula = "Formula/z3store.rb"
const commit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const other = "1111111111111111111111111111111111111111"
const existing_ref = '[{"ref":"refs/heads/bump-z3store-0.4.0","object":{"type":"commit","sha":"1111111111111111111111111111111111111111"}}]'
const curl_limits = ["--connect-timeout" "30" "--max-time" "120" "--max-redirs" "10" "--noproxy" "*"]
const proxy_names = [
  HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy
]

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
def record-call [cmd: string, args: list] {
  let gh = ($env.GH_TOKEN? | default "")
  let brew = ($env.HOMEBREW_GITHUB_API_TOKEN? | default "")
  let config = ($env.GH_CONFIG_DIR? | default "")
  let record = {
    cmd: $cmd
    args: $args
    default_host: ($env.GH_HOST? == null)
    enterprise_absent: ($env.GH_ENTERPRISE_TOKEN? == null and $env.GITHUB_ENTERPRISE_TOKEN? == null)
    config: $config
    isolated: ($cmd == "gh" and ($config | path dirname) == $env.TMPDIR and
      ($config | path type) == "dir" and (ls -a $config | is-empty))
    read_token_absent: ($env.Z3STORE_READ_TOKEN? == null)
    tap_auth: ($gh == "stub-bump-token" and $brew == "stub-bump-token")
    anonymous: ([$gh $brew $env.GITHUB_TOKEN? $env.HOMEBREW_TAP_BUMP_TOKEN?] | all {|t| $t | is-empty })
    # Each fixture value carries its own variable name.
    proxies: ([
      $env.HTTP_PROXY? $env.HTTPS_PROXY? $env.ALL_PROXY? $env.NO_PROXY?
      $env.http_proxy? $env.https_proxy? $env.all_proxy? $env.no_proxy?
    ] | compact | uniq)
  }
  $"($record | to json --raw)\n" | save --append $env.STUB_LOG
}

def respond [lookup: string, payload: string] {
  let fault = ($env.STUB_FAULT | from json)
  if $lookup in $fault.lookups {
    let stdout = ($fault.stdout? | default $payload)
    if $stdout != "" { print -n $stdout }
    if $lookup == "release" { print -n "\n"; print -n ($fault.status? | default "200") }
    if $fault.non_utf8? == true {
      print -e -n $fault.stderr
      0x[ff] | ^cat out> /dev/stderr
    } else if $fault.code != 0 or $fault.stderr? != null {
      print -e ($fault.stderr? | default $"stubbed ($lookup) failure")
    }
    exit $fault.code
  }
  print -n $payload
  if $lookup == "release" { print -n "\n200" }
}
'
  let brew_src = $preamble + '
def --wrapped main [...args] {
  record-call "brew" $args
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
  record-call "gh" $args
  match $args.0 {
    "api" => {
      if $args.1 == "repos/Eugene3dotdev/homebrew-tap/pulls?state=open&base=main&per_page=100" {
        if "--paginate" not-in $args or "--slurp" not-in $args { exit 2 }
        respond "pulls" $env.STUB_PAGES
      } else if $args.1 =~ "^repos/Eugene3dotdev/homebrew-tap/git/matching-refs/heads/" {
        respond "refs" $env.STUB_MATCHING_REFS_JSON
      } else {
        print -e $"unexpected gh api call: ($args)"
        exit 2
      }
    }
    "attestation" => {
      if $args.1 != "verify" or (open --raw $args.2) != "fixture\n" or $args.3 != "--bundle" { exit 2 }
      let bundles = (open --raw $args.4 | lines | each {|line| $line | from json --strict })
      if $bundles != [{proof: 1} {proof: 2}] { exit 2 }
      respond "proof" "verified"
    }
    _ => {
      print -e $"unexpected gh subcommand: ($args.0)"
      exit 2
    }
  }
}
'

  let curl_src = $preamble + '
def --wrapped main [...args] {
  # Older Nu parses numeric script arguments as integers.
  let args = ($args | each {|arg| $arg | into string })
  record-call "curl" $args
  let url = ($args | last | into string)
  let api = "https://api.github.com/repos/Eugene3dotdev/z3store"
  let web = "https://github.com/Eugene3dotdev/z3store"
  let digest = ("fixture\n" | hash sha256)
  let limits = ($env.STUB_CURL_LIMITS | from json)
  if ($url | str starts-with $"($api)/releases/tags/") {
    if ($args | drop) != ["-q" "--silent" "--show-error" "--proto" "=https" "--write-out" "\\n%{http_code}" ...$limits] { exit 2 }
    let release = {
      tag_name: ($url | path basename)
      target_commitish: "main"
      draft: false
      prerelease: false
      published_at: "2026-12-01T00:00:00Z"
    }
    respond "release" ($release | to json --raw)
    return
  }
  if ($args | drop) != ["-q" "--fail" "--silent" "--show-error" "--location" "--proto" "=https" ...$limits] { exit 2 }
  if ($url | str starts-with $"($api)/commits/refs/tags/") {
    respond "tag" ({sha: $env.STUB_TAG_COMMIT} | to json --raw)
  } else if ($url | str starts-with $"($web)/releases/download/") and ($url | str ends-with "/SHA256SUMS") {
    respond "download" "fixture\n"
  } else if $url == $"($api)/attestations/sha256:($digest)?predicate_type=provenance" {
    let entries = [{bundle: {proof: 1}} {bundle: null, bundle_url: "https://example.org/attestations/45.json.sn?sig=fixture"}]
    respond "attestations" ({attestations: $entries} | to json --raw)
  } else if ($url | str starts-with $"($api)/attestations/sha256:") {
    respond "attestations" ({attestations: []} | to json --raw)
  } else if $url == $"($web)/attestations/45/download" {
    respond "bundle" ({proof: 2} | to json --raw)
  } else if ($url | str starts-with $"($web)/archive/refs/tags/") {
    if "archive" in ($env.STUB_FAULT | from json | get lookups) { respond "archive" "" }
    open --raw $env.STUB_ARCHIVE | ^cat
    exit ($env.STUB_CURL_EXIT | into int)
  } else {
    print -e "unexpected URL"
    exit 2
  }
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
    STUB_PAGES: "[[]]"
    STUB_MATCHING_REFS_JSON: "[]"
    STUB_FAULT: '{"lookups":[]}'
    STUB_TAG_COMMIT: $commit
    STUB_ARCHIVE: ($stub_root | path join "release.gz")
    STUB_CURL_EXIT: "0"
    STUB_CURL_LIMITS: ($curl_limits | to json --raw)
    TMPDIR: $stub_root
    GITHUB_REPOSITORY: "Eugene3dotdev/homebrew-tap"
    GITHUB_EVENT_NAME: "repository_dispatch"
    HOMEBREW_TAP_BUMP_TOKEN: "stub-bump-token"
    HOMEBREW_GITHUB_API_TOKEN: "stale-setup-token"
    GH_TOKEN: "stale-gh-token"
    GITHUB_TOKEN: "stale-actions-token"
    GH_HOST: "enterprise.example.test"
    GH_CONFIG_DIR: $stub_root
    GH_ENTERPRISE_TOKEN: "enterprise-cli-fixture"
    GITHUB_ENTERPRISE_TOKEN: "alternate-enterprise-fixture"
    Z3STORE_READ_TOKEN: "caller-read-only"
    DISPATCH_TAG: ""
    DISPATCH_VERSION: ""
    DISPATCH_COMMIT: $commit
    INPUT_TAG: ""
    INPUT_COMMIT: $commit
    DRY_RUN: "false"
  }
  let proxies = ($proxy_names | reduce -f {} {|name, acc| $acc | insert $name $"http://($name).invalid:9" })
  let merged = ($base_env | merge $proxies | merge $extra_env)

  let res = (with-env $merged {
    if $workflow {
      let command = (open $workflow_path | get jobs.bump.steps | where name == "Bump formula" | first | get run)
      cd $repo_root
      ^$nu_bin -n -c $command | complete
    } else {
      ^$nu_bin -n $bump_script ...$argv | complete
    }
  })

  let calls = if ($log_file | path exists) {
    open --raw $log_file | lines | where { |l| $l | is-not-empty } | each { |l| $l | from json }
  } else {
    []
  }

  # Check every invocation, including errors and early exits for open PRs.
  for call in $calls {
    if not $call.default_host { error make { msg: $"($name) passed GH_HOST to ($call.cmd)" } }
    if not $call.enterprise_absent { error make { msg: $"($name) passed enterprise credentials to ($call.cmd)" } }
    if $call.proxies != [] { error make { msg: $"($name) passed proxies to ($call.cmd) ($call.args.0): ($call.proxies | str join ' ')" } }
    if $call.cmd == "gh" {
      if not $call.isolated or ($call.config | path exists) {
        error make { msg: $"($name) must use an empty disposable gh config directory" }
      }
      if $call.args.0 == "api" and ($call.args | skip 2 | first 2) != ["--hostname" "github.com"] {
        error make { msg: $"($name) must target github.com for ($call.args.1)" }
      }
    }
    if not $call.read_token_absent {
      error make { msg: $"($name) passed Z3STORE_READ_TOKEN to ($call.cmd) ($call.args.0)" }
    }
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
  let expected = {livecheck: 1, info: 1, release: 2, tag: 3, pulls: 4, refs: 5}
  assert-true (($calls | length) == ($expected | get $first)) $"($name) must stop at ($first): ($calls)"
  if $fault.code != 0 {
    assert-true ($result.stderr | str contains "failed with exit code 1") $"($name) must check status first: ($result.stderr)"
  }
  print $"PASS: ($name) stops before deleting or bumping"
  $result.stderr | str trim
}

def test-read-failures [] {
  check-failed-read "stderr-pulls" {lookups: [pulls], code: 1, stdout: ""}
  check-failed-read "status-before-parse" {lookups: [pulls], code: 1, stdout: "["}
  check-failed-read "strict-json" {lookups: [pulls], code: 0, stdout: "[[]] # comment"}
  for item in [
    {name: "no-pages", data: '[]'}
    {name: "bad-page", data: '[[],{}]'}
    {name: "missing-repo", data: '[[{"number":42,"title":"edit","base":{"ref":"main"},"head":{"ref":"branch"}}]]'}
  ] {
    check-failed-read $item.name {lookups: [pulls], code: 0, stdout: $item.data}
  }

  let ref = {ref: "refs/heads/bump-z3store-0.4.0"}
  let pull = {number: 1, title: "x", base: {ref: "main"}, head: {ref: "x", repo: null}}
  for item in [
    [name lookup source data];
    [ref-entry-string refs "gh api matching-refs" ["not-a-record"]]
    [ref-object-string refs "gh api matching-refs" [($ref | insert object "not-a-record")]]
    [ref-object-list refs "gh api matching-refs" [($ref | insert object [$other])]]
    [ref-sha-record refs "gh api matching-refs" [($ref | insert object {sha: {nested: 1}})]]
    [ref-sha-number refs "gh api matching-refs" [($ref | insert object {sha: 1})]]
    [ref-sha-short refs "gh api matching-refs" [($ref | insert object {sha: "abc"})]]
    [pull-head-string pulls "open pull requests" [[($pull | update head "not-a-record")]]]
    [pull-repo-string pulls "open pull requests" [[($pull | update head.repo "not-a-record")]]]
  ] {
    let message = (check-failed-read $item.name {lookups: [$item.lookup], code: 0, stdout: ($item.data | to json --raw)})
    assert-true ($message == $"unexpected response from ($item.source)") $"($item.name) must name the malformed response: ($message)"
  }

  let invalid_fields = {
    release: '{"tag_name":"v0.4.0","draft":false,"prerelease":false,"published_at":null}'
    tag: '{"sha":"abc"}'
    pulls: '[[],[{"number":false}]]'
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

def reject-livecheck-tag [pattern: string, tag: string] {
  assert-true ($tag | parse --regex $pattern | is-empty) $"livecheck must reject ($tag)"
}

def test-stable-tags [] {
  # Exercise the formula's actual capture using regex syntax shared by Nu and Homebrew.
  let text = (open --raw ($repo_root | path join $tap_formula))
  let pattern = (parse-formula $text | livecheck-regex)
  let valid = ["v0.4.0" "v1.0.0" "v10.20.30"]
  let invalid = [
    "v1.0" "v1.0.0.1" "v0.04.0" "V0.4.0" "v0.4.0-rc.1"
    "v01.0.0" "v1.0.00" "0.4.0" "v1.2.3+build"
  ]
  for tag in ($valid | append $invalid) {
    let version = ($tag | str replace -r '^v' '')
    if $tag in $valid {
      let captured = ($tag | parse --regex $pattern)
      assert-true (($captured | get -o 0.capture0) == $version) $"livecheck must capture ($version) from ($tag)"
    } else {
      reject-livecheck-tag $pattern $tag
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
  test-livecheck-regex $text $pattern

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

def assert-token-scope [result: record] {
  for call in $result.calls {
    let tap_call = (($call.cmd == "gh" and $call.args.0 == "api") or
      ($call.cmd == "brew" and $call.args.0 == "bump-formula-pr"))
    let correct = if $tap_call { $call.tap_auth } else { $call.anonymous }
    assert-true $correct $"wrong credential scope for ($call.cmd) ($call.args.0)"
  }
}

def test-diagnostics [] {
  for value in ["enterprise-cli-fixture" "alternate-enterprise-fixture"] {
    let result = (run-case "enterprise-diagnostic" {DISPATCH_TAG: $value, DISPATCH_VERSION: "0.4.0"})
    assert-stopped $result
    assert-true (($result.stderr | str trim) == "[redacted]") "enterprise credential in tag diagnostic"
  }
  print "PASS: both enterprise credentials are redacted from diagnostics"

  for lookup in [pulls bump] {
    for noise in ["%FF" "%E0%A4%A" "%FF\n" "%E0%A4%A\n" "Autho\nrization: Bearer stub-bump-token HTTP 401\r\n\tstale-gh-token\n" "stub-\n"] {
      let fault = {lookups: [$lookup], code: 37, stderr: $"($noise)HTTP 403 stub-bump-token", stdout: "stub-bump-token"}
      let result = (run-case $"unsafe-($lookup)" {
        DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0", STUB_FAULT: ($fault | to json -r)
      } --workflow)
      let source = if $lookup == "pulls" { "open pull requests" } else { "brew bump-formula-pr" }
      let code = if $lookup == "pulls" { 1 } else { 37 }
      assert-true ($result.exit_code == $code and $result.stdout == "") $"($lookup) leaked output or lost status"
      assert-true (($result.stderr | str trim) == $"($source) failed with exit code 37 HTTP 403 [redacted]") $"unsafe ($lookup) diagnostic"
    }
    print $"PASS: ($lookup) keeps exit and HTTP status through invalid escapes, folded headers and fragments"
  }
  for item in [
    [lookup detail];
    [pulls "HTTP 403"]
    [release "HTTP 404"]
    [download "HTTP 429"]
    [proof "source digest mismatch"]
    [archive "503 Service Unavailable"]
  ] {
    let padding = ("x" | fill --character "x" --width 700)
    let diagnostic = $"  (ansi red)($item.detail)(ansi reset)\n stub-bump-token stale-gh-token stale-setup-token stale-actions-token\rAuthorization: Bearer sample-value ($padding) END-MARKER"
    let fault = {lookups: [$item.lookup], code: 1, stderr: $diagnostic}
    let result = (run-case $"diagnostic-($item.lookup)" {
      GITHUB_EVENT_NAME: "schedule"
      STUB_FAULT: ($fault | to json --raw)
    })
    assert-stopped $result
    # Nu can wrap the message onto multiple diagnostic lines.
    let message = ($result.stderr | ansi strip | str replace --all --regex '\s+\|\s+' " ")
    assert-true ($message | str contains $item.detail) $"missing ($item.detail) for ($item.lookup)"
    assert-true ($message !~ 'stub-bump-token|stale-|sample-value|END-MARKER') "sensitive or unbounded diagnostic"
    assert-true ($message | str contains "[redacted]") "missing redaction"
    print $"PASS: ($item.lookup) surfaces bounded, sanitized stderr"
  }
}

def test-command-output [] {
  let manual = {GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: "v0.4.0"}
  let padding = ("A" | fill --character "A" --width 700)
  let diagnostic = $"HTTP 403 stub-bump-token stale-gh-token stale-setup-token stale-actions-token\nAuthorization: Bearer sample-value\n($padding) END-MARKER"
  for preview in ["false" "true"] {
    let name = $"bump-failure-preview-($preview)"
    let fault = {lookups: [bump], code: 37, stdout: "stub-bump-token", stderr: $diagnostic}
    let result = (run-case $name ($manual | merge {DRY_RUN: $preview, STUB_FAULT: ($fault | to json --raw)}) --workflow)
    let args = ($result.calls | last | get args)
    assert-true ($args.0 == "bump-formula-pr" and ("--dry-run" in $args) == ($preview == "true")) "wrong bump mode"
    assert-true ($result.exit_code == 37 and $result.stdout == "") $"($name) must preserve status and suppress failed stdout"
    let message = ($result.stderr | str trim)
    assert-true (($message | str length) <= 512 and $message =~ 'exit code 37.*HTTP 403') $"($name) lost reason or limit"
    assert-true ($message =~ '\[redacted\]' and $message !~ 'stub-|stale-|sample-value|END-MARKER') $"($name) leaked output"
    print $"PASS: ($name) reports a bounded failure and exits 37"
  }

  for item in [
    [name detail];
    [literal "stub-bump-token"]
    [encoded "stub%2Dbump%2dtoken"]
    [folded "Authorization: Bearer sample-value\r\n space-part\r\n\ttab-part"]
    [partial "stub-bump-"]
    [short "stub-"]
  ] {
    let fault = {lookups: [pulls], code: 37, stderr: $"HTTP 403 ($item.detail)"}
    let result = (run-case $item.name ($manual | merge {STUB_FAULT: ($fault | to json --raw)}) --workflow)
    assert-stopped $result
    assert-true ($result.stderr =~ 'exit code 37.*HTTP 403.*\[redacted\]') $"($item.name) lost reason or status"
    assert-true ($result.stderr !~ 'stub[-%]|Authorization|sample-value|space-part|tab-part') $"($item.name) leaked material"
    print $"PASS: ($item.name) credentials omitted"
  }

  for binary in [false true] {
    let fault = {lookups: [pulls], code: 37, stderr: "HTTP 403 forbidden", non_utf8: $binary}
    let result = (run-case $"binary-($binary)" ($manual | merge {STUB_FAULT: ($fault | to json --raw)}) --workflow)
    assert-stopped $result
    assert-true ($result.stderr =~ 'exit code 37.*HTTP 403 forbidden') "stderr must retain the HTTP reason"
    assert-true (($result.stderr | str contains "[non-utf8 stderr]") == $binary) "incorrect binary stderr label"
    print $"PASS: HTTP failure retained with binary stderr = ($binary)"
  }

  let auth = "Authorization: token sample-value\r\n space-part\r\n\ttab-part HTTP 401"
  let fault = {lookups: [bump], code: 37, stderr: $auth}
  let fallback = (run-case "unknown-failure" ($manual | merge {STUB_FAULT: ($fault | to json --raw)}))
  assert-true ($fallback.exit_code == 37 and ($fallback.stderr | str trim) == "brew bump-formula-pr failed with exit code 37 [redacted]") "header mistaken for failure reason"
  print "PASS: an ambiguous failure suppresses the entire folded header"
}

def check-pr-link [name: string, output: string, expected: record] {
  let fault = {lookups: [bump], code: 0, stdout: $output}
  let input = {DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0", STUB_FAULT: ($fault | to json -r)}
  let result = (run-case $name $input --workflow)
  assert-true ($result.exit_code == 0 and $result.stderr == "") $"($name) failed to bump"
  assert-true (($result.stdout | str trim) == ($expected | to json -r)) $"($name) reported the wrong PR"
}

def test-github-output [] {
  let pr = "https://github.com/Eugene3dotdev/homebrew-tap/pull/99"
  let url = "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.4.0.tar.gz"
  let verified = {formula: "eugene3dotdev/tap/z3store", url: $url, sha256: (archive $commit | hash sha256)}
  let dispatch = {DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0"}
  let manual = {GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: "v0.4.0", DRY_RUN: "true"}
  let opaque = "private-first-line\nunrelated-second-line"
  let invalid = [
    ($pr | str replace "homebrew-tap" "other")
    ($pr | str replace "github.com" "githubXcom")
    ($pr | str replace "99" "0")
    ($pr | str replace "99" "012")
    $"($pr)x"
    $"x($pr)"
  ] | str join " "
  let later = "https://github.com/Eugene3dotdev/homebrew-tap/pull/101"
  let mixed = ($pr | str replace "github.com/Eugene3dotdev/homebrew-tap" "GitHub.COM/eugene3dotdev/Homebrew-Tap")
  for item in [
    [name text];
    [invalid-links $invalid]
    [hyphen $"($pr)-fixture-only"]
    [dot $"($pr).invalid"]
    [embedded $"https://other.invalid/?return=($pr)"]
    [broken $"($pr)-broken"]
    [unknown-page $"($pr)/files-extra"]
    [mismatched ("<" + $pr + ")")]
    [bad-escape $"($pr)?q=%zz"]
    [two-fragments $"($pr)#one#two"]
    [downgrade ($pr | str replace "https:" "http:")]
    [userinfo ($pr | str replace "github.com" "user@github.com")]
    [port ($pr | str replace "github.com" "github.com:443")]
    [embedded-markdown ("https://other.invalid/?return=[PR](" + $pr + ")")]
    [broken-markdown ("[PR](" + $pr)]
    [markdown-junk ("[PR](" + $pr + ")tail")]
    [markdown-zero ("[PR](" + ($pr | str replace "99" "0") + ")")]
    [markdown-embedded ("https://other.invalid/?return=[View pull request](<" + $pr + ">)")]
    [markdown-unbalanced ("[View pull request](<" + $pr + ")")]
    [markdown-suffix ("[View pull request](<" + $pr + ">)tail")]
    [markdown-wrong-page ("[View pull request](<" + $mixed + "/files-extra>)")]
    [markdown-nested-url ("[View pull request](<https://other.invalid/?return=" + $pr + ">)")]
  ] {
    check-pr-link $item.name $item.text $verified
    check-pr-link $"($item.name)-then-valid" $"($item.text)\n($later)" ($verified | insert pr $later)
    print $"PASS: ($item.name) neither supplies a PR nor hides the next link"
  }

  for item in [
    [name text];
    [bare $pr]
    [markdown ("[PR](" + $pr + ")")]
    [markdown-label ("Created [View pull request](" + $pr + ")")]
    [markdown-angle ("[PR](<" + $pr + ">)")]
    [markdown-combined ("See [View pull request](<" + $mixed + "/files?diff=split#diff-42>).")]
    [host ($pr | str replace "github.com" "GitHub.COM")]
    [owner ($pr | str replace "Eugene3dotdev" "eugene3dotdev")]
    [markdown-mixed ("[PR](" + ($pr | str replace "github.com/Eugene" "GitHub.com/eugene") + "/files#diff-42).")]
    [query $"($pr)?q=one%20two&w=1"]
    [fragment $"($pr)#discussion_r42"]
    [files $"($pr)/files"]
    [commits $"($pr)/commits"]
    [checks $"($pr)/checks"]
    [combined $"<($pr)/files?diff=split#diff-123>,"]
    [parentheses ("(" + $pr + ").")]
    [quoted ('"' + $pr + '"')]
    [apostrophes ("'" + $pr + "'")]
    [backticks ("`" + $pr + "`")]
    [brackets $"[($pr)]"]
    [punctuation $"($pr)."]
    [tab $"created\t(ansi green)($pr)(ansi reset)!"]
  ] {
    check-pr-link $item.name $"($item.text) ($later)" ($verified | insert pr $pr)
    print $"PASS: ($item.name) reports the first canonical tap PR link"
  }

  for item in [
    {scheme: "github_pat_", body: ("11ABCDEF0123456789ABCD_" + ("Z" | fill -c "Z" -w 59))}
    {scheme: "ghs_", body: ("88ZYXWVU" + ("K" | fill -c "K" -w 28))}
  ] {
    let token = ($item.scheme + $item.body)
    let auth = {HOMEBREW_TAP_BUMP_TOKEN: $token, Z3STORE_READ_TOKEN: $opaque}
    let encoded = ($token | encode hex | str replace -ar '..' '%$0')
    let prefix = ($item.body | str substring -g 0..<5)
    let wrapped = $"($item.body | str substring 0..<4)\r\n  ($item.body | str substring 4..)"
    let details = [
      $token $item.scheme ($item.scheme + ($prefix | str substring 0..<4)) $prefix $encoded
      ($prefix | encode hex | str replace -ar '..' '%$0')
      ($encoded | str replace -a '%' '%25') $wrapped ($item.body | str substring (-25)..) $opaque
      $"Authorization: Bearer\r\n\t($token)"
    ]
    for mode in [
      {name: "normal", event: $dispatch, expected: ($verified | insert pr $pr)}
      {name: "preview", event: $manual, expected: ({dry-run: true} | merge $verified)}
    ] {
      for detail in $details {
        let output = $"($invalid)\n($detail)\ncreated (ansi green)($pr)(ansi reset)?extra=unsafe\nsha256=fake"
        let fault = {lookups: [bump], code: 0, stdout: $output, stderr: $detail}
        let input = ($auth | merge $mode.event | merge {STUB_FAULT: ($fault | to json --raw)})
        let result = (run-case $mode.name $input --workflow)
        let args = ($result.calls | last | get args)
        assert-true (("--dry-run" in $args) == ($mode.name == "preview")) "wrong bump mode"
        assert-true ($result.exit_code == 0 and $result.stderr == "") $"($mode.name) unexpected failure or stderr"
        assert-true (($result.stdout | str trim) == ($mode.expected | to json -r)) $"($mode.name) must emit only verified fields"
      }
      print $"PASS: ($item.scheme) ($mode.name) reports only the expected source and PR fields"
    }

    let fault = {lookups: [archive], code: 22, stderr: "curl: (22) The requested URL returned error: 404"}
    let input = ($auth | merge $dispatch | merge {STUB_FAULT: ($fault | to json --raw)})
    let result = (run-case "archive-404" $input --workflow)
    assert-stopped $result
    let expected = $"fetch ($url) failed with exit code 22 returned error: 404 [redacted]"
    assert-true ($result.exit_code == 1 and ($result.stderr | str trim) == $expected) "lost archive diagnostic"
    print $"PASS: ($item.scheme) preserves archive errors"
  }
}

def test-read-token [] {
  for item in [
    {kind: "structured", scheme: "ghp_", body: "ABcDE0123456789readFixtureOnly42"}
    {kind: "opaque", scheme: "", body: "unrelated-private\nsecond-private-part"}
  ] {
    let token = ($item.scheme + $item.body)
    let input = {Z3STORE_READ_TOKEN: $token, GITHUB_EVENT_NAME: "schedule"}
    let echo = {lookups: [bump], code: 0, stdout: $item.body, stderr: $token}
    let result = (run-case "anonymous-read" ($input | merge {STUB_FAULT: ($echo | to json -r)}) --workflow)
    assert-true ($result.exit_code == 0 and ($result.calls | last | get args.0) == "bump-formula-pr") "incomplete scheduled bump"
    assert-true ($result.stderr == "" and $result.stdout !~ 'ABcDE|private|ghp_') "read token in bump result"
    assert-token-scope $result
    for lookup in [pulls proof bump] {
      let fault = {lookups: [$lookup], code: 37, stdout: $token, stderr: $"HTTP 403 ($item.body)"}
      let failed = (run-case "read-failure" ($input | merge {STUB_FAULT: ($fault | to json -r)}) --workflow)
      assert-token-scope $failed
      let code = if $lookup == "bump" { 37 } else { 1 }
      assert-true ($failed.exit_code == $code and $failed.stdout == "") $"wrong ($lookup) failure"
      assert-true ($failed.stderr =~ 'exit code 37 HTTP 403 \[redacted\]' and $failed.stderr !~ 'ABcDE|private|ghp_') "read token in failure"
    }
    let encoded = ($item.body | encode hex | str replace -ar '..' '%25$0')
    let wrapped = $"($item.body | str substring 0..<3)\n($item.body | str substring 3..)"
    for tag in [$token $item.body $encoded $wrapped ($item.body | lines | last) ($item.body | str substring (-25)..)] {
      let result = (run-case "invalid-tag" {Z3STORE_READ_TOKEN: $token, DISPATCH_TAG: $tag, DISPATCH_VERSION: "0.4.0"} --workflow)
      assert-true ($result.exit_code == 1 and ($result.calls | is-empty)) "expected early tag failure"
      assert-true ($result.stdout == "" and ($result.stderr | str trim) == "[redacted]") "sensitive tag in diagnostic"
    }
    print $"PASS: ($item.kind) read token stays out of children and diagnostics"
  }
}

def test-output-limit [] {
  # Exercise the diagnostic path directly. Success summaries never echo prose.
  use ../scripts/bump-z3store.nu safe-output
  for cluster in ["z" "🍺" "👍🏽" "🇦🇹" "e\u{301}" "漢" "é" "👩‍💻" "👨‍👩‍👧‍👦" "❤️" "👩🏽‍💻"] {
    for size in [511 512] {
      let padding = ("a" | fill -c "a" -w ($size - 1))
      let expected = ($padding + $cluster)
      let exact = ($expected | safe-output [])
      assert-true ($exact == $expected and ($exact | str length -g) == $size) $"altered ($cluster) at ($size)"
      if $size == 512 {
        for tail in ["x" "longer!"] {
          let capped = ($expected + $tail | safe-output [])
          assert-true ($capped == $expected and ($capped | str length -g) == 512 and $capped !~ '\u{FFFD}') $"split ($cluster)"
        }
      }
    }
  }
  let cleaned = ("A\u{1}\u{85}\u{202e}\u{fffd}B" | safe-output [])
  assert-true ($cleaned == "A B") "unsafe controls or replacement character in diagnostic"
  for text in ["%FF" "%E0%A4%A" "%2525252541" "Autho\nrization: folded" "%25\n73tub-value"] {
    assert-true (($text | safe-output ["stub-value"]) == "[redacted]") "unsafe encoded or wrapped diagnostic"
  }
  print "PASS: diagnostics preserve complete graphemes through position 512 and strip unsafe controls"
}

def test-non-upgrades [] {
  let published = {tag_name: "v0.3.1", published_at: "2026-12-01T00:00:00Z", draft: false, prerelease: false}
  let api = "https://api.github.com/repos/Eugene3dotdev/z3store"
  for current in ["0.3.1" "0.5.0"] {
    for event in ["schedule" "workflow_dispatch"] {
      let result = (run-case $"discovery-($event)-($current)" {
        GITHUB_EVENT_NAME: $event, STUB_LIVECHECK_VERSION: "0.3.1", STUB_CURRENT_VERSION: $current
      })
      let commands = ($result.calls | each {|call| $call.args.0 })
      assert-true ($result.exit_code == 0 and $commands == [livecheck info]) "discovery must stop before publication"
    }

    for event in [
      {GITHUB_EVENT_NAME: "workflow_dispatch", INPUT_TAG: "v0.3.1"}
      {GITHUB_EVENT_NAME: "repository_dispatch", DISPATCH_TAG: "v0.3.1", DISPATCH_VERSION: "0.3.1"}
    ] {
      for item in [
        [name status body];
        [missing 404 {message: "Not Found", status: "404"}]
        [draft 200 ($published | merge {draft: true, published_at: null})]
        [prerelease 200 ($published | merge {prerelease: true})]
        [wrong-commit 200 $published]
        [published 200 $published]
      ] {
        let name = $"($event.GITHUB_EVENT_NAME)-($current)-($item.name)"
        let fault = {lookups: [release], code: 0, status: $item.status, stdout: ($item.body | to json -r)}
        let result = (run-case $name ($event | merge {
          STUB_CURRENT_VERSION: $current
          STUB_TAG_COMMIT: (if $item.name == "wrong-commit" { $other } else { $commit })
          STUB_FAULT: ($fault | to json -r)
        }) --workflow)
        assert-token-scope $result
        let calls = ($result.calls | each {|call| $call.args | last })
        let reads = ["eugene3dotdev/tap/z3store" $"($api)/releases/tags/v0.3.1"]
        let expected = if $item.name in [published wrong-commit] { $reads | append $"($api)/commits/refs/tags/v0.3.1" } else { $reads }
        assert-true ($calls == $expected and ($result.calls | all {|c| $c.anonymous })) $"($name) unexpected calls: ($calls)"
        if $item.name == "published" {
          assert-true ($result.exit_code == 0 and $result.stderr == "" and $result.stdout =~ "is not newer") $"($name) must be a clean no-op"
        } else {
          assert-stopped $result
        }
      }
    }
    print $"PASS: v0.3.1 with ($current) installed skips discovery reads and validates explicit retries"
  }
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

  for event in [$schedule $manual $dispatch] {
    let trigger = ($event.GITHUB_EVENT_NAME? | default "repository_dispatch")
    for failure in [release download attestations bundle proof] {
      let fault = {lookups: [$failure], code: 1}
      let name = $"($trigger)-failed-($failure)"
      let result = (run-case $name ($event | merge {STUB_FAULT: ($fault | to json --raw)}))
      assert-stopped $result
      assert-true ($result.stderr | str contains "failed with exit code 1") $"($name) lost the failing command status"
      assert-true ((call-summary $result.calls | str join " ") !~ "/archive/") $"($name) fetched unverified source"
      print $"PASS: ($name) stops before the archive or bump"
    }
  }

  let changed = {lookups: [download], code: 0, stdout: "changed\n"}
  let unproven = (run-case "changed-checksums" ($dispatch | merge {STUB_FAULT: ($changed | to json --raw)}))
  assert-stopped $unproven
  assert-true ($unproven.stderr | str contains "no provenance attestations") "dispatch must look up the downloaded checksum digest"
  print "PASS: repository_dispatch rejects changed SHA256SUMS without matching provenance"

  for payload in ['{}' '{"attestations":[]}' '{"attestations":[{"bundle_url":"https://example.org/bad"}]}' '{"attestations":[{"bundle":[]}]}' ] {
    let fault = {lookups: [attestations], code: 0, stdout: $payload}
    for event in [$schedule $dispatch] {
      let result = (run-case "invalid-attestations" ($event | merge {STUB_FAULT: ($fault | to json --raw)}))
      assert-stopped $result
      assert-true (($result.calls | last | get cmd) == "curl") "invalid bundle should stop before verification"
    }
    print "PASS: missing or invalid attestation data stops schedule and repository_dispatch"
  }

  for item in [
    [name payload];
    [string-entry '{"attestations":["bad"]}']
    [numeric-url '{"attestations":[{"bundle_url":123}]}']
    [late-string-entry '{"attestations":[{"bundle":{"proof":1}},"bad"]}']
  ] {
    let fault = {lookups: [attestations], code: 0, stdout: $item.payload}
    let result = (run-case $item.name ($dispatch | merge {STUB_FAULT: ($fault | to json --raw)}))
    assert-stopped $result
    assert-true (($result.stderr | str trim) == "invalid attestation entry") $"($item.name) must name the bad entry: ($result.stderr)"
    assert-true (glob ($stub_root | path join "z3store-release.*") | is-empty) $"($item.name) left scratch directories"
    print $"PASS: ($item.name) reports an invalid attestation entry and cleans up"
  }

  let published = {tag_name: "v0.4.0", published_at: "2026-12-01T00:00:00Z", draft: false, prerelease: false}
  for item in [
    [name change valid];
    [bad-time {published_at: "not-a-timestamp"} false]
    [bad-day {published_at: "2026-02-29T12:00:00Z"} false]
    [non-utc {published_at: "2026-01-02T03:04:05+01:00"} false]
    [upper-mismatch {target_commitish: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"} false]
    [upper-match {target_commitish: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"} true]
    [branch {target_commitish: "release/0.4", published_at: "2024-02-29T01:02:03.123+00:00"} true]
  ] {
    let fault = {lookups: [release], code: 0, stdout: ($published | merge $item.change | to json -r)}
    for event in [$schedule ($manual | update INPUT_TAG "") $manual $dispatch] {
      let result = (run-case $item.name ($event | merge {STUB_FAULT: ($fault | to json -r)}) --workflow)
      assert-token-scope $result
      if $item.valid {
        assert-true ($result.exit_code == 0 and (call-summary $result.calls | last) == (expected-bump "0.4.0")) $"($item.name) should bump: ($result.stderr)"
      } else {
        assert-stopped $result
        let endpoint = if $item.name == "upper-mismatch" { "commits/refs/tags" } else { "releases/tags" }
        assert-true (($result.calls | last | get args | last) | str ends-with $"/($endpoint)/v0.4.0") $"($item.name) stopped at wrong read"
      }
    }
    print $"PASS: all release paths validate ($item.name)"
  }
  let missing = '{"message":"Not Found","status":"404"}'
  for item in [
    [name status body];
    [missing 404 $missing]
    [draft 200 ($published | merge {draft: true, published_at: null} | to json -r)]
    [prerelease 200 ($published | merge {prerelease: true} | to json -r)]
  ] {
    let fault = {lookups: [release], code: 0, status: $item.status, stdout: $item.body}
    for event in [$schedule ($manual | update INPUT_TAG "") $manual $dispatch] {
      let result = (run-case $item.name ($event | merge {STUB_FAULT: ($fault | to json -r)}) --workflow)
      assert-token-scope $result
      let calls = ($result.calls | each {|c| $c.args | last })
      assert-true (($calls | last) == "https://api.github.com/repos/Eugene3dotdev/z3store/releases/tags/v0.4.0") "must stop at publication"
      if $event == $manual or $event == $dispatch {
        assert-stopped $result
      } else {
        let expected = {formula: "eugene3dotdev/tap/z3store", tag: "v0.4.0", status: "release-pending", retry: "next-run"}
        assert-true ($result.exit_code == 0) $"($item.name) should defer discovery"
        let warning = "::warning title=z3store release pending::v0.4.0 has no published stable release; the weekly schedule will retry"
        assert-true (($result.stderr | str trim) == $warning) $"($item.name) must warn on the run page: ($result.stderr)"
        assert-true (($result.stdout | from json --strict) == $expected) "unexpected pending release fields"
        assert-true (($calls | length) == 3 and ($result.calls | first | get args.0) == "livecheck") "only discovery may defer"
      }
    }
    print $"PASS: ($item.name) defers livecheck only and rejects asserted publication"
  }

  for failure in [
    [status code body];
    [401 0 $missing] [403 0 $missing] [429 0 $missing] [500 0 $missing] [503 0 $missing]
    [404 28 $missing] [404 0 "["] [404 0 "{}"] [404 0 '{"message":"Bad credentials"}']
    [404 0 '{"message":"Not Found","status":null}'] [404 0 '{"message":"Not Found","status":"503"}']
    [200 0 $missing] [200 0 "{"] [200 0 '{"tag_name":"v0.4.0","draft":true}']
    [000 0 $missing] [bad 0 $missing]
  ] {
    let fault = {lookups: [release], code: $failure.code, status: $failure.status, stdout: $failure.body, stderr: "HTTP 404"}
    let result = (run-case "bad-discovery" ($schedule | merge {STUB_FAULT: ($fault | to json -r)}))
    assert-stopped $result
    assert-true (($result.calls | length) == 3 and $result.stdout == "") "release lookup failure must stop discovery"
  }
  print "PASS: discovery rejects transport, HTTP, schema and JSON failures despite misleading 404 text"

  for change in [{tag_name: "v0.4.1"} {target_commitish: $other} {draft: "true"} {draft: true, tag_name: "v0.5.0"} {published_at: null}] {
    let name = $"bad-release-($change | columns | first)"
    let fault = {lookups: [release], code: 0, stdout: ($published | merge $change | to json --raw)}
    let result = (run-case $name ($schedule | merge {STUB_FAULT: ($fault | to json --raw)}))
    assert-stopped $result
    print $"PASS: ($name) rejected"
  }

  let result = (run-case "published-stable-tag" $schedule)
  let calls = (call-summary $result.calls)
  assert-true ($result.exit_code == 0) $"published release should bump: ($result.stderr)"
  assert-token-scope $result
  let downloads = ($result.calls | where cmd == "curl" | each {|c| $c.args | last})
  assert-true ("https://api.github.com/repos/Eugene3dotdev/z3store/releases/tags/v0.4.0" in $downloads) "must check Release publication"
  assert-true ("https://api.github.com/repos/Eugene3dotdev/z3store/commits/refs/tags/v0.4.0" in $downloads) "must peel the release tag"
  let proof = ($calls | where {|c| $c | str starts-with "gh attestation verify "} | first)
  assert-true ($proof | str ends-with $"--signer-workflow Eugene3dotdev/z3store/.github/workflows/release.yml --source-ref refs/tags/v0.4.0 --source-digest ($commit)") "attestation must bind signer, tag and commit"
  assert-true (($calls | last) == (expected-bump "0.4.0")) "published bump must use verified digest"
  let archives = ($downloads | where {|url| $url | str contains "/archive/" })
  assert-true ($archives == ["https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.4.0.tar.gz"]) "must fetch the formula archive exactly once"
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
    assert-true (($result.stdout | from json --strict | get dry-run) == true) "occupied branch must still yield one preview"
    print $"PASS: ($name) performs zero writes"
  }

  for arg in ["--dry-rnu" "unexpected"] {
    let result = (run-case $"unsupported-($arg)" $dispatch [$arg])
    assert-stopped $result
    assert-true ($result.calls | is-empty) $"unexpected argument ($arg) must fail before any calls"
    print $"PASS: argument ($arg) rejected before work"
  }

  let other = {number: 1, title: "z3store 0.4.0 compatibility notes", base: {ref: "main"}, head: {ref: "notes", repo: {full_name: "fork/tap"}}}
  let titled = ($other | update title "z3store 0.4.0")
  let exact = ($titled | update head.repo.full_name "Eugene3dotdev/homebrew-tap")
  let fork = ($other | update head.ref "bump-z3store-0.4.0")
  for item in [
    {name: "misleading-title", pr: $other}
    {name: "wrong-base", pr: ($exact | update base.ref "dev")}
    {name: "fork-head", pr: $fork}
    {name: "fork-title", pr: $titled}
    {name: "fork-title-and-head", pr: ($titled | update head.ref "bump-z3store-0.4.0")}
    {name: "deleted-fork-title", pr: ($titled | update head.repo null)}
  ] {
    let input = ($dispatch | merge {STUB_PAGES: ([[$item.pr]] | to json --raw)})
    let result = (run-case $item.name $input)
    let calls = (call-summary $result.calls)
    assert-true ($result.exit_code == 0) $"($item.name) should bump: ($result.stderr)"
    assert-true (($calls | last) == (expected-bump "0.4.0")) $"($item.name) suppressed a valid bump"
    print $"PASS: ($item.name) does not suppress a valid bump"
  }

  for count in [30 100] {
    let first_page = (1..$count | each {|n| $other | update number $n })
    let pages = [$first_page [($exact | update number ($count + 1))]]
    let result = (run-case $"later-title-($count)" ($dispatch | merge {STUB_PAGES: ($pages | to json --raw)}))
    assert-true ($result.exit_code == 0 and ($result.stdout | str contains "PR already open")) "later exact title should skip"
    assert-true (($result.calls | last | get args.0) == "api" and ($result.calls | length) == 4) "must stop at paginated PR lookup"
    print $"PASS: exact title after ($count) results skips the bump"
  }

  let lowercase = ($exact | update head.repo.full_name "eugene3dotdev/homebrew-tap")
  for pr in [$lowercase ($lowercase | update title "edited" | update head.ref "bump-z3store-0.4.0")] {
    let result = (run-case "lowercase-tap" ($dispatch | merge {STUB_PAGES: ([[$pr]] | to json --raw)}))
    let calls = (call-summary $result.calls)
    assert-true ($result.exit_code == 0 and ($result.stdout | str contains "PR already open")) $"lowercase tap name must count as tap-owned: ($calls)"
    assert-true (not ($calls | any {|c| $c =~ 'bump-formula-pr' })) $"lowercase tap PR was bumped again: ($calls)"
  }
  print "PASS: tap ownership ignores case for both the title and the bump branch"

  let failure = (run-case "bump-failure" ($dispatch | merge {STUB_FAULT: '{"lookups":["bump"],"code":37}'}))
  assert-true ($failure.exit_code == 37) $"bump exit code lost: ($failure.exit_code)"
  print "PASS: Homebrew failure reaches the caller"
}

# Homebrew 7.0.22 only warns about duplicate PRs in a third-party tap. If
# another version stops the bump, the log must name the reason safely.
def test-duplicate-pr [] {
  let dispatch = {DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0"}
  let pr = "z3store 0.4.0 stub-bump-token https://github.com/Eugene3dotdev/homebrew-tap/pull/7"
  let advice = "Duplicate PRs must not be opened.\nManually open these PRs if you are sure that they are not duplicates (and tell us that in the PR)."
  for item in [
    [name stderr reason];
    [exact $"Error: These open pull requests are duplicates:\n($pr) HTTP 403\n($advice)" "pull requests are duplicates"]
    [possible $"Error: These open pull requests might be duplicates:\n($pr)\n($advice)" "pull requests might be duplicates"]
    [advice-only $"Error: ($advice)\nstale-gh-token" "Duplicate PRs must not be opened"]
    [folded-header $"Authorization: Bearer stub-bump-token\r\n\tstale-gh-token\nError: ($advice)" "Duplicate PRs must not be opened"]
  ] {
    let fault = {lookups: [bump], code: 1, stdout: "stub-bump-token", stderr: $item.stderr}
    let result = (run-case $"duplicate-($item.name)" ($dispatch | merge {STUB_FAULT: ($fault | to json --raw)}) --workflow)
    let bump = ($result.calls | last | get args)
    assert-true ($bump.0 == "bump-formula-pr" and "--force" not-in $bump) $"bump must not pass --force: ($bump)"
    let checks = ($result.calls | where {|c| $c.cmd == "gh" and $c.args.0 == "api" })
    assert-true (($checks | length) == 2) "both tap checks must precede the bump"
    assert-true ($result.exit_code == 1 and $result.stdout == "") $"($item.name) leaked output or lost status"
    let expected = $"brew bump-formula-pr failed with exit code 1 ($item.reason) [redacted]"
    assert-true (($result.stderr | str trim) == $expected) $"($item.name) must name the duplicate PR safely: ($result.stderr)"
    print $"PASS: ($item.name) duplicate PR error is named without its title, link or tokens"
  }
}

def test-network-limits [] {
  let result = (run-case "network-limits" {GITHUB_EVENT_NAME: "schedule"})
  let reads = ($result.calls | where cmd == "curl")
  for call in $reads {
    assert-true (($call.args | drop | last 8) == $curl_limits) $"unbounded curl call: ($call.args)"
  }
  assert-true ($result.exit_code == 0 and ($reads | length) == 6) $"expected six bounded reads: ($result.stderr)"
  # run-case rejects proxy settings in each of these calls.
  assert-true (($result.calls | get cmd | uniq | sort) == [brew curl gh]) "must exercise every network command"
  print "PASS: curl is bounded and direct, and curl, gh and brew inherit no proxy settings"
}

const core_draft = "drafts/homebrew-core/Formula/z3store.rb"
const gitstore = "Formula/gitstore.rb"
const formula_blocks = ["def install" "livecheck do" "test do"]

# Parse the two levels used by these formulae. Keep source indexes so a
# fixture edit can target the same declaration without rewriting comments.
def parse-formula [text: string] {
  let lines = ($text | str replace -a "\r\n" "\n" | split row "\n")
  mut active = []
  mut comment = false
  mut scope = "outside"
  for row in ($lines | enumerate) {
    if $comment {
      if $row.item =~ '^=end(\s|$)' { $comment = false }
      continue
    }
    if $row.item =~ '^=begin(\s|$)' {
      $comment = true
      continue
    }
    let code = ($row.item | str trim --left)
    if $code == "" or ($code | str starts-with "#") { continue }

    $active = ($active | append {index: $row.index, code: $code, scope: $scope})
    if $code =~ '^class\b' {
      assert-true ($scope == "outside") "unexpected formula class"
      $scope = "class"
    } else if $code in $formula_blocks {
      assert-true ($scope == "class") "unclosed formula block"
      $scope = $code
    } else if $code == "end" {
      assert-true ($scope not-in ["outside" "closed"]) "unmatched formula end"
      $scope = if $scope == "class" { "closed" } else { "class" }
    } else {
      assert-true ($scope not-in ["outside" "closed"]) "code outside formula class"
      assert-true ($code !~ '^(?:=end|end|def|test|livecheck)\b') "unsupported formula block syntax"
    }
  }
  assert-true (not $comment) "unterminated formula comment"
  assert-true ($scope == "closed") "unclosed formula block"
  {lines: $lines, active: $active}
}

# Count declarations before extracting the pattern so a malformed second
# rule cannot disappear during parsing.
def livecheck-regex [file: string = $tap_formula] {
  let rules = ($in.active | where code =~ '^regex\b')
  if $file != $tap_formula {
    assert-true ($rules | is-empty) $"unexpected regex in ($file)"
    return
  }
  assert-true ($rules | where scope != "livecheck do" | is-empty) "regex outside livecheck do"
  assert-true (($rules | length) == 1) "expected one active livecheck regex"
  let match = ($rules.0.code | str trim | parse --regex '^regex\(/(?<pattern>.+)/\)$')
  assert-true ($match | is-not-empty) "invalid livecheck regex declaration"
  $match.0.pattern
}

def check-formula [file: string, text: string] {
  let formula = (parse-formula $text)
  let active = $formula.active
  let class = if $file == $gitstore { "Gitstore" } else { "Z3store" }
  assert-true ($active.0.code == $"class ($class) < Formula") $"invalid formula class in ($file)"
  let blocks = ($active | where code in $formula_blocks | get code | sort)
  let expected = if $file == $tap_formula { $formula_blocks } else { ["def install" "test do"] }
  assert-true ($blocks == $expected) $"unexpected formula blocks in ($file)"
  let install = ($active | where scope == "def install")
  assert-true (($install | get code) == ['system "zig", "build", *std_zig_args(release_mode: :safe)' "end"]) $"nonstandard Zig build in ($file)"

  let stable = ($active | where code == "url :stable" | get scope)
  let allowed = if $file == $tap_formula { ["livecheck do"] } else { [] }
  assert-true ($stable == $allowed) $"invalid livecheck URL in ($file)"
  $formula | livecheck-regex $file | ignore
  let urls = ($active | where code =~ '^url\b' and code != "url :stable")
  let hashes = ($active | where code =~ '^sha256\b')
  assert-true (($urls | length) == 1 and $urls.0.scope == "class" and $urls.0.code =~ '^url "https://github\.com/Eugene3dotdev/z3store/archive/refs/tags/v(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}\.tar\.gz"$') $"noncanonical release URL in ($file)"
  assert-true (($hashes | length) == 1 and $hashes.0.scope == "class" and $hashes.0.code =~ '^sha256 "[0-9a-f]{64}"$') $"invalid sha256 in ($file)"
  let fields = ($active | where scope == "class" | get code)
  assert-true ('depends_on "zig@0.16" => :build' in $fields) $"missing Zig pin in ($file)"
  assert-true ($active | where code =~ '^license\b' | is-empty) $"unverified license in ($file)"

  if $file == $gitstore {
    let versions = ($active | where code =~ '^version\b')
    assert-true (($versions | length) == 1 and $versions.0.scope == "class" and $versions.0.code == 'version "0.2.2"') "wrong gitstore version"
    assert-true ($active | where code =~ '^head\b' | is-empty) "gitstore must only install its stable release"
    assert-true ($urls.0.code == 'url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.2.2.tar.gz"') "wrong gitstore archive"
    assert-true ($hashes.0.code == 'sha256 "c33fc5a6ea001b2d2027aa5d5457702724b6e3164871d375d08f2e697509ba27"') "wrong gitstore v0.2.2 sha256"
    let legacy = ($fields | str join "\n")
    assert-true ($legacy !~ '(?i)eugot' and $legacy =~ 'brew install eugene3dotdev/tap/z3store') "stale gitstore rename"
    assert-true ('homepage "https://github.com/Eugene3dotdev/z3store"' in $fields) "wrong gitstore homepage"
  }
}

def test-formulae [root?: path] {
  let root = ($root | default $repo_root)
  for file in [$tap_formula $core_draft $gitstore] {
    check-formula $file (open --raw ($root | path join $file))
  }
}

def edit-formula [pattern: string, change: closure, scope: string = "class"] {
  let source = (parse-formula $in)
  let matches = ($source.active | where {|row| $row.scope == $scope and $row.code =~ $pattern })
  assert-true (($matches | length) == 1) $"expected one active line in ($scope) matching ($pattern)"
  let index = $matches.0.index
  let replacement = (do $change ($source.lines | get $index))
  $source.lines | update $index $replacement | str join "\n"
}

def reject-formula [file: string, pattern: string, change: closure, reason: string, scope: string = "class"] {
  let valid = $in
  let invalid = ($valid | edit-formula $pattern $change $scope)
  assert-true ($invalid != ($valid | str replace -a "\r\n" "\n")) $"unchanged ($pattern) in ($file)"
  let failure = (try { check-formula $file $invalid; "" } catch {|err| $err.msg })
  assert-true ($failure == $"ASSERTION FAILED: ($reason)") $"expected '($reason)', got '($failure)'"
}

def test-livecheck-regex [text: string, pattern: string] {
  let rule = '^regex\b'
  let scope = "livecheck do"
  let lf = ($text | str replace -a "\r\n" "\n")
  let crlf = ($lf | str replace -a "\n" "\r\n")
  let padded = ($lf | edit-formula $rule {|line| $"($line) \t" } $scope)
  for control in [$lf $crlf $padded] {
    assert-true ((parse-formula $control | livecheck-regex) == $pattern) "whitespace changed the livecheck pattern"
  }
  print "PASS: LF, CRLF and trailing whitespace select the same livecheck pattern"

  let loose = '    regex(/^v(.+)$/)'
  for before in [true false] {
    let changed = ($text | edit-formula $rule {|line|
      let history = $"=begin historical rule\n($line)\n=end"
      if $before { $"($history)\n($loose)" } else { $"($loose)\n($history)" }
    } $scope)
    let selected = (parse-formula $changed | livecheck-regex)
    assert-true ($selected == '^v(.+)$') "historical regex masked the active rule"
    let failure = (try { reject-livecheck-tag $selected "v1.0"; "" } catch {|err| $err.msg })
    assert-true ($failure == "ASSERTION FAILED: livecheck must reject v1.0") "loose rule escaped tag validation"
  }
  print "PASS: a loose livecheck rule fails tag validation with history in either order"

  let count_error = "expected one active livecheck regex"
  $text | reject-formula $tap_formula $rule {|line| $"=begin historical rule\n($line)\n=end" } $count_error $scope
  $text | reject-formula $tap_formula $rule {|line| $"# ($line)" } $count_error $scope
  $text | reject-formula $tap_formula $rule {|line| $"($line)\n($line)" } $count_error $scope
  $text | reject-formula $tap_formula $rule {|line| $line + "\n" + 'regex("bad")' } $count_error $scope
  $text | reject-formula $tap_formula $rule {|line| 'regex("bad")' } "invalid livecheck regex declaration" $scope
  $text | reject-formula $tap_formula '^livecheck do$' {|line| $"($loose)\n($line)" } "regex outside livecheck do"
  for file in [$core_draft $gitstore] {
    open --raw ($repo_root | path join $file)
      | reject-formula $file '^def install$' {|line| $"($loose)\n($line)" } $"unexpected regex in ($file)"
  }
  print "PASS: only the tap allows one active regex inside livecheck do"
}

def fixture-release [version: string, digest: string] {
  $in
    | edit-formula '^url "' {|line| $line | str replace -r '".*"$' $'"https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v($version).tar.gz"' }
    | edit-formula '^sha256 "' {|line| $line | str replace -r '".*"$' $'"($digest)"' }
}

def assert-release [text: string, version: string, digest: string] {
  let fields = (parse-formula $text | get active | where scope == "class" | get code)
  assert-true ($'url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v($version).tar.gz"' in $fields and $'sha256 "($digest)"' in $fields) $"expected release v($version)"
}

def test-formula-edits [text: string, version: string, digest: string] {
  # Put both kinds of history before the active fields. Exercise seeding
  # and negative edits with the same CRLF input and mixed indentation.
  let history = '  url "https://github.com/Eugene3dotdev/z3store/archive/refs/tags/v0.1.0.tar.gz"'
  let sha = '  sha256 "1111111111111111111111111111111111111111111111111111111111111111"'
  let comments = $"# ($history)\n# ($sha)\n=begin history\n($history)\n($sha)\n  license \"MIT\"\n=end"
  let formatted = ($text
    | edit-formula '^url "' {|line| $"($comments)\n ($line | str trim)" }
    | edit-formula '^sha256 "' {|line| $"\t($line | str trim)" }
    | str replace -a "\n" "\r\n")
  check-formula $tap_formula $formatted
  let bumped = ($formatted | fixture-release $version $digest)
  check-formula $tap_formula $bumped
  assert-release $bumped $version $digest
  assert-true ($bumped | str contains $comments) "fixture changed historical fields"
  $formatted | reject-formula $tap_formula '^url "' {|line| "" } $"noncanonical release URL in ($tap_formula)"
  $formatted | reject-formula $tap_formula '^sha256 "' {|line| "" } $"invalid sha256 in ($tap_formula)"
  for change in [{|line| "" } {|line| $"($line)\n($line)" }] {
    let ambiguous = ($formatted | edit-formula '^url "' $change)
    let failure = (try { $ambiguous | fixture-release $version $digest; "" } catch {|err| $err.msg })
    assert-true ($failure =~ '^ASSERTION FAILED: expected one active line in class') "seeding needs exactly one active archive URL"
  }
  print "PASS: fixture edits preserve history and accept CRLF, spaces and tabs"
}

def test-tap-only-bump [] {
  let root = ($stub_root | path join "formulae")
  let files = [$tap_formula $core_draft $gitstore]
  let original = "4e612fb24f0d1b10e9904a360e3163d7a0f46af5d5837fe351149405d36293aa"
  let upgrade = "556a5d656c66a508883c58f226e6790ab728dbcc36ece955e72dfae1f3ab76ea"
  # Seed the historical pair even after the checked-in releases advance.
  for file in $files {
    let dest = ($root | path join $file)
    mkdir ($dest | path dirname)
    let text = (open --raw ($repo_root | path join $file))
    if $file == $gitstore {
      $text | save $dest
    } else {
      $text | fixture-release "0.3.1" $original | save $dest
    }
  }
  test-formulae $root

  let tap = ($root | path join $tap_formula)
  let draft_path = ($root | path join $core_draft)
  let draft = (open --raw $draft_path)
  assert-release $draft "0.3.1" $original
  test-formula-edits (open --raw $tap) "0.4.0" $upgrade
  let bumped = (open --raw $tap | fixture-release "0.4.0" $upgrade)
  $bumped | save -f $tap
  assert-release $bumped "0.4.0" $upgrade
  assert-true ((open --raw $draft_path) == $draft) "draft should stay at v0.3.1"
  test-formulae $root
  print "PASS: tap v0.4.0 and separately pinned core draft v0.3.1"

  let hide = {|line| $"=begin\n($line)\n=end" }
  let remove = {|line| "" }
  for file in $files {
    let text = (open --raw ($root | path join $file))
    let url_error = $"noncanonical release URL in ($file)"
    let sha_error = $"invalid sha256 in ($file)"
    let zig_error = $"missing Zig pin in ($file)"
    $text | reject-formula $file '^url "' {|line| $line | str replace -r '/refs/tags/v[0-9.]+' '/refs/heads/main' } $url_error
    $text | reject-formula $file '^sha256 "' {|line| 'sha256 "bad"' } $sha_error
    $text | reject-formula $file '^depends_on "zig@0\.16"' $remove $zig_error
    $text | reject-formula $file '^def install$' {|line| $"  license \"MIT\"\n($line)" } $"unverified license in ($file)"
    $text | reject-formula $file '^system "zig"' {|line| '    system "zig", "build", "--prefix", prefix' } $"nonstandard Zig build in ($file)" "def install"
    print $"PASS: ($file) rejects non-tag sources, bad hashes, nonstandard builds, missing Zig pins and unverified licenses"

    $text | reject-formula $file '^url "' $hide $url_error
    $text | reject-formula $file '^sha256 "' $hide $sha_error
    $text | reject-formula $file '^depends_on "zig@0\.16"' $hide $zig_error
    $text | reject-formula $file '^end$' {|line| $"($line)\n=begin" } "unterminated formula comment"
    print $"PASS: ($file) ignores inactive fields and rejects unterminated comments"

    $text | reject-formula $file '^url "' {|line| $"($line)\n  url :stable" } $"invalid livecheck URL in ($file)"
    $text | reject-formula $file '^end$' {|line| $"($line)\nend" } "unmatched formula end"
    for scope in ["class" "def install" "test do"] {
      $text | reject-formula $file '^end$' $remove "unclosed formula block" $scope
    }
    if $file == $tap_formula {
      $text | reject-formula $file '^end$' $remove "unclosed formula block" "livecheck do"
      $text | reject-formula $file '^livecheck do$' {|line| $"($line)\n  end\n($line)" } $"unexpected formula blocks in ($file)"
    }
    print $"PASS: ($file) rejects misplaced stable URLs and broken block boundaries"
  }

  let legacy = (open --raw ($root | path join $gitstore))
  $legacy | reject-formula $gitstore '^def install$' {|line| $"  head \"https://github.com/Eugene3dotdev/z3store.git\"\n($line)" } "gitstore must only install its stable release"
  for change in [$remove $hide {|line| 'version "0.9.9"' } {|line| $"($line)\n($line)" }] {
    $legacy | reject-formula $gitstore '^version\b' $change "wrong gitstore version"
  }
  print "PASS: deprecated gitstore rejects a development build and requires one active version matching its archive"
}

def run-all [] {
  test-formulae
  print "PASS: tap and core draft each have a stable source, Zig pin and no license declaration"
  print "PASS: gitstore points to the renamed tap"
  test-tap-only-bump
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
  let proofs = ($s4 | where {|c| $c | str starts-with "gh attestation verify " })
  assert-true (($proofs | length) == 1 and ($proofs.0 | str ends-with $"--source-ref refs/tags/v0.4.0 --source-digest ($commit)")) "dispatch must verify the published tag and commit"
  assert-true (($s4 | last) == (expected-bump "0.4.0")) $"expected bump call last, got: ($s4)"
  assert-token-scope $r4
  print "PASS: repository_dispatch with matching tag and version bumps using dedicated token"

  let wrong_repo = (run-case "unexpected-repository" {
    DISPATCH_TAG: "v0.4.0", DISPATCH_VERSION: "0.4.0", GITHUB_REPOSITORY: "Eugene3dotdev/z3store"
  })
  assert-true ($wrong_repo.exit_code != 0 and ($wrong_repo.calls | is-empty)) "tap token cannot follow another repository"
  print "PASS: unexpected repository rejected before any calls"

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
    STUB_PAGES: '[[{"number":42,"title":"Edited title","base":{"ref":"main"},"head":{"ref":"bump-z3store-0.4.0","repo":{"full_name":"Eugene3dotdev/homebrew-tap"}}}]]'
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
    STUB_PAGES: '[[{"number":43,"title":"z3store 0.4.0","base":{"ref":"main"},"head":{"ref":"release","repo":{"full_name":"Eugene3dotdev/homebrew-tap"}}}]]'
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
  assert-token-scope $r12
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
  assert-true ($wf.permissions == {} and $job.permissions == {contents: read}) "only job contents read is allowed"
  assert-true ($job.runs-on == "ubuntu-24.04") "bump runner must be pinned"
  let checkout = $job.steps.1
  assert-true ($job.steps.0.uses =~ '^Homebrew/actions/setup-homebrew@' and $checkout.uses =~ '^actions/checkout@') "checkout must follow workspace setup"
  assert-true ($checkout.with == {fetch-depth: 0, persist-credentials: false}) "checkout must use the event ref and workspace without persisting credentials"
  assert-true (($job.steps | last | get name) == "Bump formula") "bump must follow checkout"
  let bump_step = ($job.steps | where name == "Bump formula" | first)
  assert-true ($bump_step.working-directory? == null and $bump_step.run =~ '(?m)^\s*\^nu scripts/bump-z3store\.nu ') "bump must use the workspace script"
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
      assert-true (not ($step.run? | default "" | str contains '${{')) "run blocks must pass inputs through env"
      let step_name = ($step.name? | default "<unnamed>")
      let step_with = ($step.with? | default {})
      let step_with_json = ($step_with | to json --raw)
      let step_token_input = ($step_with.token? | default "" | into string)
      assert-true (not ($step_token_input | str contains $secret_name)) $"step ($step_name) must not pass ($secret_name) in with.token"
      assert-true (not ($step_with_json | str contains $secret_name)) $"step ($step_name) with must not reference ($secret_name): ($step_with_json)"

      if $step_name == "Bump formula" {
        let step_env = ($step.env? | default {})
        assert-true (($step_env.HOMEBREW_TAP_BUMP_TOKEN? | default "") == $secret_expr) "Bump formula step env must set HOMEBREW_TAP_BUMP_TOKEN from secret"
        assert-true ($step_env.GH_TOKEN? == null and $step_env.HOMEBREW_GITHUB_API_TOKEN? == null) "write credentials must be scoped inside the script"
        assert-true (not ($step_env | reject HOMEBREW_TAP_BUMP_TOKEN | to json --raw | str contains $secret_name)) "secret must be passed only once"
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

  test-non-upgrades
  test-publication
  test-diagnostics
  test-command-output
  test-github-output
  test-read-token
  test-output-limit
  test-retries
  test-duplicate-pr
  test-network-limits
  test-read-failures
  test-stable-tags
}

try {
  run-all
  ^rm -rf -- $stub_root
  print "ALL TESTS PASSED"
} catch { |err|
  if ($stub_root | path exists) {
    ^rm -rf -- $stub_root
  }
  error make { msg: $err.msg }
}
