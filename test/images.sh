#!/usr/bin/env bash
# Runs images.yml's own run blocks (extracted with yq, never copied) against
# fixtures: the images JSON validation, the build and push loops, the pin lines
# with a values-key each, and one deploy commit for several files.
# Needs bash, yq v4, jq, git and GNU sed (on macOS: gsed is shimmed in).
# Usage: test/images.sh [path/to/.github/workflows]
set -uo pipefail
W=${1:-$(dirname "$0")/../.github/workflows}
WF=$W/images.yml
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir "$T/bin"
if ! sed --version >/dev/null 2>&1; then
  g=$(command -v gsed) || { echo "FAIL need GNU sed (gsed)"; exit 1; }
  ln -s "$g" "$T/bin/sed"
fi
export PATH="$T/bin:$PATH"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
fails=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fails=$((fails + 1)); }
step() { # job name out: the run block, or stop (a renamed step must fail loudly)
  yq ".jobs.$1.steps[] | select(.name == \"$2\") | .run" "$WF" > "$3"
  [ -s "$3" ] || { echo "FAIL extract '$2'"; exit 1; }
}

# 1. Shape. The security steps are image.yml's, byte for byte (env, if and run).
same() { # job name...: the named steps of both files, compared as JSON
  local sel='.jobs.'$1'.steps[] | select(' n=''; shift
  for s in "$@"; do sel+="${n:+ or }.name == \"$s\""; n=1; done; sel+=')'
  if [ "$(yq -o=json -I0 "[$sel] | length" "$WF")" = "$#" ] && diff <(yq -o=json -I0 "$sel" "$W/image.yml") <(yq -o=json -I0 "$sel" "$WF") >/dev/null; then ok "images.yml == image.yml: $*"; else bad "images.yml drifted from image.yml: $*"; fi
}
same build "Pick the Infisical login" "Read the registry password from Infisical" "Read the registry password over Forgejo OIDC" \
  "Keep only the registry password" "Remove the Infisical secrets file" "Registry login" "Registry logout" "Check buildah" "Compute the image tag" "Record the built commit"
same deploy "Install yq" "Switch to the deploy branch" "Skip a stale run" "Bump the pinned image tag" "Commit and push"
# The guard's publish step differs from image.yml's in its VALUES env only.
pj() { yq -o=json -I0 '.jobs.guard.steps[] | select(.name == "Decide whether this run may publish") | del(.env.VALUES)' "$1"; }
if [ "$(pj "$W/image.yml")" = "$(pj "$WF")" ]; then ok "guard: publish step == image.yml's (VALUES env aside)"; else bad "guard: publish step drifted from image.yml"; fi
# shellcheck disable=SC2016 # a literal ${{, not a shell expansion
if [ "$(yq '.jobs.guard.steps[] | select(.name == "Decide whether this run may publish") | .env.VALUES' "$WF")" = '${{ steps.vf.outputs.value }}' ]; then ok "guard: VALUES is the values files of every image"; else bad "guard: VALUES env"; fi
if [ "$(yq '."enable-openid-connect"' "$WF")" = true ]; then ok "asks Forgejo for an OIDC token (workflow level)"; else bad "no workflow-level enable-openid-connect"; fi
step_runs=$(yq '.jobs.build.steps[].run | select(. != null)' "$WF")
sudos=$(grep -oE 'sudo( +[^ ]+){0,2}' <<<"$step_runs")
if grep -vqE '^sudo -n buildah$' <<<"$sudos"; then bad "build job: every sudo is 'sudo -n buildah'"; else ok "build job: every sudo is 'sudo -n buildah'"; fi
if grep -qwE 'yq|node|npx|apt-get' <<<"$step_runs"; then bad "build job: no yq/node/apt-get on the LXC"; else ok "build job: no yq/node/apt-get on the LXC"; fi
runs=$(yq '.jobs[].steps[].run | select(. != null)' "$WF")
# shellcheck disable=SC2016 # a literal ${{, not a shell expansion
if grep -qF '${{' <<<"$runs"; then bad "an expression inside a run block"; else ok "no expression inside a run block"; fi
for j in $(yq '.jobs | keys | .[]' "$WF"); do
  if [ "$(yq ".jobs.$j.timeout-minutes // \"\"" "$WF")" != "" ]; then ok "job $j has timeout-minutes"; else bad "job $j has no timeout-minutes"; fi
done
# shellcheck disable=SC2016 # a literal ${{, not a shell expansion
if [ "$(yq '.jobs.build.concurrency.group' "$WF")" = "ukubi-ci-images-\${{ github.repository }}-\${{ inputs.group && format('{0}-', inputs.group) || '' }}\${{ github.ref }}" ]; then ok "build: one concurrency group per repo and ref (and optional group)"; else bad "build concurrency group"; fi
if [ "$(yq '.jobs.build.if' "$WF")" = "needs.guard.outputs.build == 'true'" ]; then ok "build job reads the guard's build"; else bad "build job if"; fi
if [ "$(yq '.jobs.deploy.if' "$WF")" = "always() && needs.build.result == 'success' && needs.guard.outputs.deploy == 'true'" ]; then ok "deploy job reads the guard's deploy only"; else bad "deploy job if"; fi
for sn in "Pick the Infisical login" "Read the registry password from Infisical" "Read the registry password over Forgejo OIDC" "Keep only the registry password" "Registry login" "Push" "Registry logout"; do
  if [[ "$(yq ".jobs.build.steps[] | select(.name == \"$sn\") | .if" "$WF")" == *"needs.guard.outputs.publish == 'true'"* ]]; then ok "publish gate on '$sn'"; else bad "no guard gate on '$sn'"; fi
done
for o in tag commit digests; do
  # shellcheck disable=SC2016 # a literal ${{, not a shell expansion
  if [ "$(yq ".on.workflow_call.outputs.$o.value" "$WF")" = "\${{ jobs.build.outputs.$o }}" ]; then ok "output $o comes from the build job"; else bad "output $o"; fi
done
# The one-job claim: exactly guard, build, deploy, whatever the number of images.
if [ "$(yq '.jobs | keys | join(",")' "$WF")" = guard,build,deploy ]; then ok "three jobs: guard, build, deploy"; else bad "job list"; fi

# 2. The guard: the values-files step, then the publish decision it feeds.
step guard "List the values files" "$T/vf.sh"
step guard "Decide whether this run may publish" "$T/pub.sh"
vfiles() { : > "$T/vfout"; IMAGES=$1 GITHUB_OUTPUT=$T/vfout bash "$T/vf.sh" >/dev/null 2>&1; sed -n 's/^value=//p' "$T/vfout"; }
decide() { # want-deploy name images EVENT REF [DEPLOY]
  local v got; v=$(vfiles "$3"); : > "$T/pout"
  EVENT=$4 REF=$5 DEFAULT_BRANCH=main PDBO=false DEPLOY=${6:-true} VALUES=$v GITHUB_OUTPUT=$T/pout bash "$T/pub.sh" >/dev/null 2>&1
  got=$(sed -n 's/^deploy=//p' "$T/pout")
  if [ "$got" = "$1" ]; then ok "guard: $2"; else bad "guard: $2 (deploy=$got)"; fi
}
ONE='[{"image":"a","dockerfile":"a/Dockerfile","values-file":"k8s/a.yaml"}]'
NONE='[{"image":"x","dockerfile":"x/Dockerfile","extra-tags":"latest"}]'
MIX='[{"image":"x","dockerfile":"x/Dockerfile"},{"image":"a","dockerfile":"a/Dockerfile","values-file":"k8s/a.yaml"},{"image":"b","dockerfile":"b/Dockerfile","values-file":"k8s/b.yaml"}]'
if [ "$(vfiles "$MIX")" = "k8s/a.yaml k8s/b.yaml" ]; then ok "values files: the images that have one, in order"; else bad "values files: '$(vfiles "$MIX")'"; fi
decide true  "push on main, one image pins: deploys" "$ONE" push refs/heads/main
decide true  "push on main, one of three pins: deploys" "$MIX" push refs/heads/main
decide false "push on main, no image pins: no deploy" "$NONE" push refs/heads/main
decide false "push on a branch: no deploy" "$MIX" push refs/heads/feat
decide false "deploy: false: no deploy" "$MIX" push refs/heads/main false
decide false "pull_request: no deploy" "$MIX" pull_request refs/pull/1/merge

# 3. Check inputs: every field, with image.yml's regexes, before any build.
step build "Check inputs" "$T/chk.sh"
chk() { # want_rc name images [VERSION_IN] [BUILD_ARGS_IN] [want substring]
  local rc=0 out; : > "$T/cout"
  out=$(IMAGES=$3 VALUES_KEY=.image.tag VERSION_IN=${4-} BUILD_ARGS_IN=${5-} GITHUB_OUTPUT=$T/cout bash "$T/chk.sh" 2>&1) || rc=$?
  if [ "$rc" = "$1" ] && { [ -z "${6-}" ] || [[ "$out" == *"$6"* ]]; }; then ok "check inputs: $2"; else bad "check inputs: $2 (rc=$rc: $out)"; fi
}
FULL='[{"image":"core","dockerfile":"core/Dockerfile","context":".","target":"prod","values-file":"k8s/c.yaml","values-key":".hooks.migrate.image.tag","version-arg":true,"extra-tags":"latest\nstable-1.2","build-args":"A=b"}]'
chk 0 "a full object passes" "$FULL" 1.2.3
chk 0 "three images, one without a values-file" "$MIX"
if [ "$(sed -n 's/^version-arg=//p' "$T/cout")" = false ]; then ok "check inputs: version-arg output false with none"; else bad "version-arg output"; fi
chk 0 "version-arg output true" "$FULL" 1.2.3; if [ "$(sed -n 's/^version-arg=//p' "$T/cout")" = true ]; then ok "check inputs: version-arg output true"; else bad "version-arg output true"; fi
chk 0 "version without any version-arg warns" "$ONE" 1.2.3 '' "::warning::version is set"
chk 1 "not JSON refused" 'nope' '' '' "non-empty JSON array"
chk 1 "an object, not an array, refused" '{"image":"a"}' '' '' "non-empty JSON array"
chk 1 "empty array refused" '[]' '' '' "non-empty JSON array"
chk 1 "an array of strings refused" '["a"]' '' '' "non-empty JSON array"
chk 1 "missing dockerfile refused" '[{"image":"a"}]' '' '' "image and dockerfile are required"
chk 1 "missing image refused" '[{"dockerfile":"D"}]' '' '' "image and dockerfile are required"
chk 1 "a number for image refused" '[{"image":1,"dockerfile":"D"}]' '' '' "image and dockerfile are required"
chk 1 "unknown key refused (a typo must not pass)" '[{"image":"a","dockerfile":"D","value-file":"x.yaml"}]' '' '' "only image, dockerfile"
chk 1 "version-arg as a string refused" '[{"image":"a","dockerfile":"D","version-arg":"true"}]' '' '' "version-arg (boolean)"
chk 1 "uppercase image refused" '[{"image":"App","dockerfile":"D"}]' '' '' "bad image name"
chk 1 "image with a ; refused" '[{"image":"a;id","dockerfile":"D"}]' '' '' "bad image name"
chk 1 "image listed twice refused" '[{"image":"a","dockerfile":"D"},{"image":"a","dockerfile":"E"}]' '' '' "image listed twice"
chk 1 "dockerfile starting with - refused" '[{"image":"a","dockerfile":"-x"}]' '' '' "bad dockerfile"
chk 1 "dockerfile with a space refused" '[{"image":"a","dockerfile":"a b"}]' '' '' "bad dockerfile"
chk 1 "dockerfile with .. refused" '[{"image":"a","dockerfile":"../x/Dockerfile"}]' '' '' "bad dockerfile"
chk 1 "context with .. refused" '[{"image":"a","dockerfile":"D","context":"a/../.."}]' '' '' "bad context"
chk 1 "context starting with - refused" '[{"image":"a","dockerfile":"D","context":"--squash"}]' '' '' "bad context"
chk 1 "target with a flag refused" '[{"image":"a","dockerfile":"D","target":"x --y"}]' '' '' "bad target"
chk 1 "values-file with .. refused" '[{"image":"a","dockerfile":"D","values-file":"../x.yaml"}]' '' '' "bad values-file"
chk 1 "values-file with a ./ segment refused" '[{"image":"a","dockerfile":"D","values-file":"k/./x.yaml"}]' '' '' "bad values-file"
chk 1 "absolute values-file refused" '[{"image":"a","dockerfile":"D","values-file":"/etc/x"}]' '' '' "bad values-file"
chk 1 "two images, one values-file refused" '[{"image":"a","dockerfile":"D","values-file":"x.yaml"},{"image":"b","dockerfile":"D","values-file":"x.yaml"}]' '' '' "values-file listed twice"
chk 1 "values-key without a dot refused" '[{"image":"a","dockerfile":"D","values-key":"image.tag"}]' '' '' "bad values-key"
chk 1 "values-key with a ; refused" '[{"image":"a","dockerfile":"D","values-key":".a.b; x"}]' '' '' "bad values-key"
chk 1 "extra-tags: a bad line refused" '[{"image":"a","dockerfile":"D","extra-tags":"latest\n-x"}]' '' '' "bad extra-tags line"
chk 1 "extra-tags: an image ref refused" '[{"image":"a","dockerfile":"D","extra-tags":"img:latest"}]' '' '' "bad extra-tags line"
chk 1 "version-arg with a shared VERSION= build-arg refused" "$FULL" 1.2.3 $'X=1\nVERSION=9' "already sets VERSION"
chk 1 "version-arg with its own VERSION= build-arg refused" '[{"image":"a","dockerfile":"D","version-arg":true,"build-args":"VERSION=9"}]' '' '' "already sets VERSION"
chk 0 "a VERSION= build-arg without version-arg passes" '[{"image":"a","dockerfile":"D","build-args":"VERSION=9"}]'
chk 0 "an unrelated MYVERSION= build-arg passes" "$FULL" 1.2.3 "MYVERSION=9"
if VALUES_KEY='.image.tag; x' IMAGES=$ONE GITHUB_OUTPUT=$T/cout bash "$T/chk.sh" >/dev/null 2>&1; then bad "check inputs: a bad values-key input must fail"; else ok "check inputs: a bad values-key input refused"; fi
mkdir -p "$T/empty"
out=$(PATH="$T/empty" IMAGES=$ONE VALUES_KEY=.image.tag GITHUB_OUTPUT=$T/cout /bin/bash "$T/chk.sh" 2>&1) || true
if [[ "$out" == *"jq is not installed"* ]]; then ok "check inputs: no jq on the runner fails loudly"; else bad "check inputs: missing jq not reported: $out"; fi

# 4. Build: one buildah bud per image, the version only where asked.
step build "Build" "$T/build.sh"
mkdir -p "$T/fake"
cat > "$T/fake/sudo" <<'FAKE'
#!/bin/bash
shift; echo "$*" >> "$FAKE_OUT"
last=${*: -1}
case " $* " in *" ${FAKE_FAIL:-@none@} "*) exit 1 ;; esac
d=$FAKE_DIGEST; case $last in *:0123456789ab) d=${FAKE_DIGEST} ;; *) d=${FAKE_EXTRA_DIGEST:-$FAKE_DIGEST} ;; esac
while [ $# -gt 0 ]; do if [ "$1" = --digestfile ]; then printf '%s' "$d" > "$2"; fi; shift; done
FAKE
chmod +x "$T/fake/sudo"
BI='[{"image":"core","dockerfile":"core/Dockerfile"},{"image":"prov","dockerfile":"prov/Dockerfile","context":"sub","target":"prod","version-arg":true,"build-args":"P=1"}]'
: > "$T/bargs"
PATH="$T/fake:$PATH" FAKE_OUT=$T/bargs FAKE_DIGEST=x TAG=0123456789ab IMAGES=$BI BUILD_ARGS=$'A=b' LAYERS=true PULL_NEWER=true \
  BUILD_SECRETS='' REGISTRY=r VERSION_ARG=VERSION=1.2.3 bash "$T/build.sh" >/dev/null 2>&1
if [ "$(grep -c '^buildah bud' "$T/bargs")" = 2 ]; then ok "build: one buildah bud per image"; else bad "build: $(cat "$T/bargs")"; fi
c=$(grep -- '-t r/core:0123456789ab' "$T/bargs"); p=$(grep -- '-t r/prov:0123456789ab' "$T/bargs")
if [[ "$c" == *"-f core/Dockerfile"* && "$c" == *"--layers"* && "$c" == *"--pull=newer"* && "$c" == *"--build-arg A=b"* && "$c" != *VERSION* && "$c" != *--target* && "$c" == *" ." ]]; then ok "build: core has the shared args, no VERSION, context ."; else bad "build core: $c"; fi
if [[ "$p" == *"-f prov/Dockerfile"* && "$p" == *"--target prod"* && "$p" == *"--build-arg VERSION=1.2.3"* && "$p" == *"--build-arg A=b"* && "$p" == *"--build-arg P=1"* && "$p" == *" sub" ]]; then ok "build: prov has its target, VERSION, both build-arg sets and its context"; else bad "build prov: $p"; fi
: > "$T/bargs"
PATH="$T/fake:$PATH" FAKE_OUT=$T/bargs FAKE_DIGEST=x FAKE_FAIL=r/core:0123456789ab TAG=0123456789ab IMAGES=$BI BUILD_ARGS='' LAYERS=false PULL_NEWER=false \
  BUILD_SECRETS='' REGISTRY=r bash "$T/build.sh" >/dev/null 2>&1; rc=$?
if [ "$rc" != 0 ] && [ "$(grep -c '^buildah bud' "$T/bargs")" = 1 ] && ! grep -q -- --layers "$T/bargs"; then ok "build: the first failing build stops the job, flags off"; else bad "build failure: rc=$rc $(cat "$T/bargs")"; fi
: > "$T/bargs"
PATH="$T/fake:$PATH" FAKE_OUT=$T/bargs FAKE_DIGEST=x TAG=0123456789ab IMAGES=$BI BUILD_ARGS='' LAYERS=false PULL_NEWER=false \
  BUILD_SECRETS='tok=s3cret' REGISTRY=r bash "$T/build.sh" >/dev/null 2>&1
if [ "$(grep -c -- '--secret id=tok,src=' "$T/bargs")" = 2 ]; then ok "build: build-secrets reach every image"; else bad "build secrets: $(cat "$T/bargs")"; fi

# 5. Push: one login's worth of pushes, a digest per image, extra tags on the default branch only.
step build "Push" "$T/push.sh"
D1=sha256:$(printf 'a%.0s' {1..64}); D2=sha256:$(printf 'b%.0s' {1..64})
pushes() { # images [REF]
  local rt="$T/rt" go="$T/pgo"; rm -rf "$rt"; mkdir "$rt"; : > "$T/pargs"; : > "$go"
  PATH="$T/fake:$PATH" FAKE_OUT="$T/pargs" FAKE_DIGEST=$D1 RUNNER_TEMP=$rt GITHUB_OUTPUT=$go GITHUB_REF=${2:-refs/heads/main} \
    DEFAULT_BRANCH=main TAG=0123456789ab IMAGES=$1 REGISTRY=r bash "$T/push.sh" > "$T/pmsg" 2>&1
}
PI='[{"image":"core","dockerfile":"d","extra-tags":"latest"},{"image":"ex","dockerfile":"d"}]'
pushes "$PI"
if [ "$(grep -c '^buildah push' "$T/pargs")" = 3 ] && grep -q 'buildah tag r/core:0123456789ab r/core:latest' "$T/pargs"; then ok "push: every image once, extra tag tagged and pushed"; else bad "push: $(cat "$T/pargs")"; fi
if [ "$(sed -n 's/^digests=//p' "$T/pgo" | jq -cS .)" = "$(jq -cnS --arg d "$D1" '{core:$d, ex:$d}')" ]; then ok "push: digests output maps each image to its digest"; else bad "push digests: $(cat "$T/pgo")"; fi
if [ "$(grep -c '^digests=' "$T/pgo")" = 1 ]; then ok "push: one digests line"; else bad "push digests lines"; fi
pushes "$PI" refs/heads/feat
if [ "$(grep -c '^buildah push' "$T/pargs")" = 2 ] && ! grep -q 'buildah tag' "$T/pargs"; then ok "push: extra tags skipped off the default branch"; else bad "push off default: $(cat "$T/pargs")"; fi
FAKE_EXTRA_DIGEST=$D2 pushes "$PI"
if grep -q '::warning::core:latest pushed a different digest' "$T/pmsg" && sed -n 's/^digests=//p' "$T/pgo" | jq -e --arg d "$D1" '.core == $d' >/dev/null; then ok "push: extra-tag digest mismatch only warns"; else bad "push mismatch: $(cat "$T/pmsg")"; fi
FAKE_FAIL=r/core:latest pushes "$PI"
if grep -q '::warning::extra tag latest of core was not pushed' "$T/pmsg" && [ "$(sed -n 's/^digests=//p' "$T/pgo" | jq 'length')" = 2 ]; then ok "push: a failing extra tag only warns, every digest kept"; else bad "push extra failure: $(cat "$T/pmsg")"; fi
if ! PATH="$T/fake:$PATH" FAKE_FAIL=r/ex:0123456789ab FAKE_OUT=$T/pargs FAKE_DIGEST=$D1 RUNNER_TEMP=$T/rt GITHUB_OUTPUT=$T/pgo GITHUB_REF=refs/heads/main DEFAULT_BRANCH=main TAG=0123456789ab IMAGES=$PI REGISTRY=r bash "$T/push.sh" >/dev/null 2>&1; then ok "push: a failed sha-tag push fails the job"; else bad "push: a failed push passed"; fi
# A failed sha push of a later image: no extra tag has moved yet.
: > "$T/pargs"; PATH="$T/fake:$PATH" FAKE_FAIL=r/ex:0123456789ab FAKE_OUT=$T/pargs FAKE_DIGEST=$D1 RUNNER_TEMP=$T/rt GITHUB_OUTPUT=$T/pgo GITHUB_REF=refs/heads/main DEFAULT_BRANCH=main TAG=0123456789ab IMAGES=$PI REGISTRY=r bash "$T/push.sh" >/dev/null 2>&1
if ! grep -q 'buildah tag' "$T/pargs"; then ok "push: every sha tag goes before any extra tag"; else bad "push order: $(cat "$T/pargs")"; fi
pushes "$PI"
if [ "$(grep -n 'buildah tag' "$T/pargs" | head -1 | cut -d: -f1)" = 3 ]; then ok "push: extra tags come after the last sha tag"; else bad "push order: $(cat "$T/pargs")"; fi
# A stale digest file is never reused: a push that writes none fails the digest read.
mkdir -p "$T/rt"; printf 'sha256:stale' > "$T/rt/digest";
if ! PATH="$T/fake:$PATH" RUNNER_TEMP=$T/rt GITHUB_OUTPUT=$T/pgo GITHUB_REF=refs/heads/feat DEFAULT_BRANCH=main TAG=0123456789ab IMAGES=$PI REGISTRY=r bash -c 'sudo() { return 0; }; export -f sudo; . "$0"' "$T/push.sh" >/dev/null 2>&1; then ok "push: a stale digest file is not pinned"; else bad "push: stale digest used"; fi
step build "Remove the local images" "$T/rmi.sh"
: > "$T/pargs"; PATH="$T/fake:$PATH" FAKE_OUT="$T/pargs" TAG=0123456789ab IMAGES=$PI REGISTRY=r bash "$T/rmi.sh" >/dev/null 2>&1
if [ "$(cat "$T/pargs")" = $'buildah rmi r/core:latest\nbuildah rmi r/core:0123456789ab\nbuildah rmi r/ex:0123456789ab' ]; then ok "rmi: per image, extra tags before the sha tag"; else bad "rmi: $(cat "$T/pargs")"; fi

# 6. The pin lines: a values-key per line, the input as the default.
step deploy "Pin the pushed digests" "$T/pin.sh"
pins_of() { sed -n '/^PINS<<PINS_EOF$/,/^PINS_EOF$/{//!p;}' "$1"; }
pin() { # want_rc name images digests [VALUES_KEY] [TAG]
  local rc=0 out; : > "$T/penv"
  out=$(TAG=${6-0123456789ab} IMAGES=$3 DIGESTS=$4 VALUES_KEY=${5-.image.tag} GITHUB_ENV=$T/penv bash "$T/pin.sh" 2>&1) || rc=$?
  if [ "$rc" = "$1" ]; then ok "pin: $2"; else bad "pin: $2 (rc=$rc: $out)"; fi
}
PV='[{"image":"core","dockerfile":"d","values-file":"k8s/c.yaml"},{"image":"mig","dockerfile":"d","values-file":"k8s/m.yaml","values-key":".hooks.migrate.image.tag"},{"image":"exec","dockerfile":"d","extra-tags":"latest"},{"image":"fore","dockerfile":"d","values-file":"k8s/f.yaml","values-key":".images.foreman"}]'
DG=$(jq -cn --arg a "$D1" --arg b "$D2" '{core:$a, mig:$b, exec:$a, fore:$a}')
pin 0 "four images, three pinned" "$PV" "$DG"
want="k8s/c.yaml 0123456789ab@$D1 .image.tag"$'\n'"k8s/m.yaml 0123456789ab@$D2 .hooks.migrate.image.tag"$'\n'"k8s/f.yaml 0123456789ab@$D1 .images.foreman"
if [ "$(pins_of "$T/penv")" = "$want" ]; then ok "pin: one line per pinned image, own key or the default, unpinned image absent"; else bad "pin lines: $(pins_of "$T/penv")"; fi
pin 0 "the values-key input is the default key" "$PV" "$DG" .api.image.tag
if [ "$(pins_of "$T/penv" | head -1)" = "k8s/c.yaml 0123456789ab@$D1 .api.image.tag" ]; then ok "pin: default key comes from the values-key input"; else bad "pin default key: $(pins_of "$T/penv")"; fi
pin 1 "a missing digest refused" "$PV" "$(jq -c 'del(.mig)' <<<"$DG")"
pin 1 "an empty digests output refused" "$PV" ''
pin 1 "a malformed digest refused" "$PV" "$(jq -c '.core = "sha256:abc"' <<<"$DG")"
pin 1 "an uppercase digest refused" "$PV" "$(jq -c --arg d "sha256:$(printf 'A%.0s' {1..64})" '.core = $d' <<<"$DG")"
pin 1 "a bad tag refused" "$PV" "$DG" .image.tag v1.2.3
pin 1 "no image with a values-file refused" '[{"image":"x","dockerfile":"d"}]' "$DG"

# 7. Deploy: every pinned file, each with its own key, in ONE commit.
step deploy "Skip a stale run" "$T/fresh.sh"; step deploy "Bump the pinned image tag" "$T/bump.sh"; step deploy "Commit and push" "$T/commit.sh"
BUILT=0123456789ab0123456789ab0123456789abcdef
mkrepo() { # dir: main with three pin files, pushed to a bare remote
  local d=$1 r="$1-remote.git"; rm -rf "$d" "$r"; mkdir -p "$d/k8s"; git init -q --bare -b main "$r"
  printf 'image:\n  tag: "old"\n' > "$d/k8s/c.yaml"
  printf 'hooks:\n  migrate:\n    image:\n      tag: "old"\n' > "$d/k8s/m.yaml"
  printf 'images:\n  foreman: "old"\n' > "$d/k8s/f.yaml"
  git -C "$d" init -q -b main; git -C "$d" remote add origin "$r"; git -C "$d" add .
  git -C "$d" -c user.name=t -c user.email=t@t commit -qm init; git -C "$d" push -q origin main
}
R=$T/dep; mkrepo "$R"
: > "$T/penv"; TAG=0123456789ab IMAGES=$PV DIGESTS=$DG VALUES_KEY=.image.tag GITHUB_ENV=$T/penv bash "$T/pin.sh" >/dev/null 2>&1
PINS=$(pins_of "$T/penv")
run() { (cd "$R" && PINS=$PINS BUILT=$BUILT VALUES_KEY=.image.tag DEPLOY_BRANCH=deploy BRANCH=main GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT=$T/fout AUTHOR=app-ci MESSAGE="chore(deploy): bump app images to 0123456789ab" bash "$1" 2>&1); }
step deploy "Switch to the deploy branch" "$T/switch.sh"
: > "$T/fout"
for s in switch fresh bump commit; do out=$(run "$T/$s.sh") || { bad "deploy: $s failed ($out)"; break; }; done
if grep -qx ok=true "$T/fout"; then ok "deploy: a first run is fresh"; else bad "deploy: stale guard"; fi
r=$R-remote.git
if [ "$(git -C "$r" show deploy:k8s/c.yaml | yq .image.tag)" = "0123456789ab@$D1" ] \
  && [ "$(git -C "$r" show deploy:k8s/m.yaml | yq .hooks.migrate.image.tag)" = "0123456789ab@$D2" ] \
  && [ "$(git -C "$r" show deploy:k8s/f.yaml | yq .images.foreman)" = "0123456789ab@$D1" ]; then ok "deploy: each file holds its own pin under its own key"; else bad "deploy: pins wrong"; fi
if [ "$(git -C "$r" rev-list --count deploy)" = 1 ] && [ "$(git -C "$r" show --format= --name-only deploy | sort | tr '\n' ' ')" = "k8s/c.yaml k8s/f.yaml k8s/m.yaml " ]; then ok "deploy: ONE commit touches all three files (the pin race is gone)"; else bad "deploy: commits $(git -C "$r" rev-list --count deploy)"; fi
if [ "$(git -C "$r" log -1 --format=%b deploy | grep -c '@sha256:')" = 3 ]; then ok "deploy: the commit body lists every pin"; else bad "deploy: body"; fi
if [ "$(git -C "$r" rev-parse main)" = "$(git -C "$R" rev-parse main)" ]; then ok "deploy: main untouched"; else bad "deploy: main moved"; fi
# A re-run of the deploy alone: nothing changes, no second commit.
: > "$T/fout"; for s in switch fresh bump commit; do run "$T/$s.sh" >/dev/null; done
if [ "$(git -C "$r" rev-list --count deploy)" = 1 ]; then ok "deploy: a re-run is a no-op"; else bad "deploy: re-run committed"; fi

echo "failures: $fails"
[ "$fails" = 0 ]
