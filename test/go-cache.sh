#!/usr/bin/env bash
# Runs actions/go-cache's "Go cache keys" block (extracted with yq, never
# copied) with a stub go, for every event the cache model names, and checks
# go-cache-save's gate. Needs bash, yq v4.
# Usage: test/go-cache.sh [path/to/actions]
set -uo pipefail
A=${1:-$(dirname "$0")/../actions}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
yq '.runs.steps[] | select(.name == "Go cache keys") | .run' "$A/go-cache/action.yml" > "$T/keys.sh"
[ -s "$T/keys.sh" ] || { echo "FAIL extract 'Go cache keys'"; exit 1; }
mkdir -p "$T/bin" "$T/repo"
cat > "$T/bin/go" <<'GO'
#!/bin/sh
case "$2" in GOVERSION) echo go1.27.4 ;; GOMODCACHE) echo /c/mod ;; GOCACHE) echo /c/build ;; esac
GO
chmod +x "$T/bin/go"
printf 'module x\n\ngo 1.27\n' > "$T/repo/go.mod"

# run <event> [job] [epoch] [GOFLAGS]: rc, then $T/out and $T/env hold the results.
run() {
  : > "$T/out"; : > "$T/env"
  (cd "$T/repo" && PATH="$T/bin:$PATH" EVENT=$1 IN_JOB=${2:-test} IN_EPOCH=${3:-e1} GOFLAGS=${4:-} RUNNER_OS=Linux \
    GITHUB_OUTPUT="$T/out" GITHUB_ENV="$T/env" bash "$T/keys.sh" >/dev/null 2>&1)
}
get() { sed -n "s/^$1=//p" "$T/$2"; }
# check <name> <command...>: ok when the command succeeds.
check() { local n=$1; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }
eq() { [ "$1" = "$2" ]; }
decide() { # event want_restore want_save
  run "$1" || { bad "$1: block failed"; return; }
  if [ "$(get restore out)" = "$2" ] && [ "$(get save out)" = "$3" ] && [ "$(get GO_CACHE_SAVE env)" = "$3" ]; then
    ok "$1: restore=$2 save=$3"
  else bad "$1: restore=$(get restore out) save=$(get save out), want $2 $3"; fi
}
# 1. Only a pull_request restores (ib:ADR-0089 B1); main's events save; anything else does neither.
decide pull_request true false
decide push false true
decide schedule false true
decide workflow_dispatch false true
decide pull_request_target false false
decide workflow_call false false
decide '' false false

# 2. -trimpath is added once, after any flags the job already set.
run push; check "GOFLAGS: set" eq "$(get GOFLAGS env)" "-trimpath"
run push test e1 "-mod=mod"; check "GOFLAGS: appended" eq "$(get GOFLAGS env)" "-mod=mod -trimpath"
run push test e1 "-mod=mod -trimpath"; check "GOFLAGS: not doubled" eq "$(get GOFLAGS env)" ""
run push test e1 "-trimpath=true"; check "GOFLAGS: -trimpath=true counts" eq "$(get GOFLAGS env)" ""

# 3. Keys: epoch, job, os, Go version, then the go.mod/go.sum hash; paths from go env.
run pull_request lint e7
k=$(get base out)
if [[ "$k" =~ ^e7-go-lint-linux-go1\.27\.4-[0-9a-f]{16}$ ]] && [ "$(get prefix out)" = "e7-go-lint-linux-go1.27.4-" ] \
  && [ "$(get GO_CACHE_BASE env)" = "$k" ]; then ok "key shape $k"; else bad "key '$k' prefix '$(get prefix out)'"; fi
check "paths from go env" eq "$(get mod out):$(get build out)" /c/mod:/c/build
printf 'x v1 h1:y\n' > "$T/repo/go.sum"; run pull_request lint e7
check "go.sum changes the key" test "$(get base out)" != "$k"

# 4. Inputs reach the shell only through env, and are checked.
check "job validated" eval '! run push "a b"'
check "epoch validated" eval '! run push test "e1;x"'
# shellcheck disable=SC2016 # literal ${{
if grep -qF '${{' "$T/keys.sh"; then bad "expression inside the run block"; else ok "no expression inside the run block"; fi

# 5. go-cache-save saves only on GO_CACHE_SAVE=true and refuses to run without go-cache.
s=$(yq '.runs.steps[] | select(.name == "Save Go cache") | .if' "$A/go-cache-save/action.yml")
check "save gated" eq "$s" "steps.paths.outputs.save == 'true'"
yq '.runs.steps[] | select(.name == "Go cache paths") | .run' "$A/go-cache-save/action.yml" > "$T/paths.sh"
nogo() { (cd "$T/repo" && PATH="$T/bin:$PATH" GITHUB_OUTPUT="$T/out" bash "$T/paths.sh" >/dev/null 2>&1); }
check "save refuses without go-cache" eval '! nogo'
: > "$T/out"; (cd "$T/repo" && PATH="$T/bin:$PATH" GO_CACHE_SAVE=false GO_CACHE_BASE=b GITHUB_OUTPUT="$T/out" bash "$T/paths.sh" >/dev/null 2>&1)
check "save passes the decision through" eq "$(get save out)" false
: > "$T/out"; (cd "$T/repo" && PATH="$T/bin:$PATH" GO_CACHE_SAVE=true GO_CACHE_BASE=e1-go-test-x GITHUB_OUTPUT="$T/out" bash "$T/paths.sh" >/dev/null 2>&1)
check "save passes the base through" eq "$(get base out)" e1-go-test-x
noBase() { (cd "$T/repo" && PATH="$T/bin:$PATH" GO_CACHE_SAVE=true GO_CACHE_BASE='' GITHUB_OUTPUT="$T/out" bash "$T/paths.sh" >/dev/null 2>&1); }
check "save refuses an empty base" eval '! noBase'
k=$(yq '.runs.steps[] | select(.name == "Save Go cache") | .with.key' "$A/go-cache-save/action.yml")
# shellcheck disable=SC2016 # literal ${{ }}
check "save key is <base>-<run id>" eq "$k" '${{ steps.paths.outputs.base }}-${{ github.run_id }}'

# 6. go-cache's restore: gated on the decision, newest base- entry first, then the prefix.
r=$(yq '.runs.steps[] | select(.name == "Restore Go cache") | .if' "$A/go-cache/action.yml")
check "restore gated" eq "$r" "steps.keys.outputs.restore == 'true'"
rk=$(yq '.runs.steps[] | select(.name == "Restore Go cache") | .with["restore-keys"]' "$A/go-cache/action.yml")
# shellcheck disable=SC2016 # literal ${{ }}
check "restore-keys: base- then prefix" eq "$rk" $'${{ steps.keys.outputs.base }}-\n${{ steps.keys.outputs.prefix }}'

echo "$fails failure(s)"
[ "$fails" = 0 ]
