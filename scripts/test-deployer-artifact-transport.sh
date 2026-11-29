#!/usr/bin/env bash
# A cloud deployer observes and publishes app images in its delegation's own
# repository of the context's project; an operator stays on the platform
# repository. gcloud and skopeo are recording fakes.
set -euo pipefail

work="$(mktemp -d -t nagare-deployer-transport.XXXXXX)"
trap 'rm -rf "$work"' EXIT
script="$PWD/scripts/inventory-artifact-transport.sh"
mkdir -p "$work/bin" "$work/config/nagare/contexts"
calls="$work/calls"

cat >"$work/bin/gcloud" <<EOF
#!$(command -v bash)
case "\$*" in
  "auth print-access-token") echo token ;;
  "config get-value project") echo proj ;;
  *) echo "unexpected gcloud \$*" >&2; exit 1 ;;
esac
EOF
cat >"$work/bin/skopeo" <<EOF
#!$(command -v bash)
echo "skopeo \$*" >>"$calls"
case " \$* " in
  *" login "*) cat >/dev/null ;;
  *" inspect --raw "*docker://*) cat "$work/manifest" ;;
  *" inspect "*docker-archive:*) echo "sha256:\$FAKE_DIGEST" ;;
  *" inspect "*docker://*broken*) echo "connection reset" >&2; exit 1 ;;
  *" inspect "*docker://*)
    [ -e "$work/registry" ] && echo "sha256:\$FAKE_DIGEST" || { echo "manifest unknown" >&2; exit 1; } ;;
  *" copy "*) touch "$work/registry" ;;
esac
EOF
chmod +x "$work/bin/gcloud" "$work/bin/skopeo"
cat >"$work/config/nagare/contexts/deployer-test.env" <<EOF
export NAGARE_MODE=cloud
export CLOUDSDK_CORE_PROJECT=proj
export NAGARE_REGISTRY_HOST=us-west1-docker.pkg.dev
export NAGARE_ARTIFACT_REGISTRY_ID=nagare
export NAGARE_BASE_DOMAIN=example.com
EOF
printf 'archive' >"$work/image.tar"
archive_digest="$(sha256sum "$work/image.tar" 2>/dev/null || shasum -a 256 "$work/image.tar")"
archive_digest="${archive_digest%% *}"
digest="$(printf 'c%.0s' {1..64})"

# run ACTION DESTINATION [VAR=value...]
run() {
  local action="$1" destination="$2"
  shift 2
  : >"$calls"
  rm -f "$work/registry"
  jq -nc --arg dest "$destination" --arg d "$digest" --arg s "$archive_digest" --arg a "$work/image.tar" \
    '{version:1,resource:"fixture",kind:"OciImageArtifact",destination:$dest,expectedDigest:$d,specDigest:$s,archive:$a,
      plan:{version:1,resource:"fixture",kind:"OciImageArtifact",destination:$dest,expectedDigest:$d,sourceDigest:$s}}' |
    env -i PATH="$work/bin:$PATH" HOME="$work" TMPDIR="$work" XDG_CONFIG_HOME="$work/config" \
      XDG_STATE_HOME="$work/state" NAGARE_CONTEXT=deployer-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
      FAKE_DIGEST="$digest" "$@" bash "$script" "$action" >"$work/out" 2>"$work/err"
}

tag() { jq -r .tag "$work/out"; }
fail() { echo "$1" >&2; cat "$work/out" "$work/err" >&2; exit 1; }

own=us-west1-docker.pkg.dev/proj/kotei-ci/site:kotei-1

run observe "$own" NAGARE_DEPLOYER=kotei-ci || fail "deployer observe of its repository failed"
[ "$(tag)" = TransportMissing ] || fail "deployer observe of its repository is not a confirmed absence"

run observe "$own" || fail "operator observe failed"
[ "$(tag)" = TransportOwnershipMismatch ] || fail "operator observed outside the platform repository"

run observe us-west1-docker.pkg.dev/other/kotei-ci/site:kotei-1 NAGARE_DEPLOYER=kotei-ci || fail "deployer observe of another project failed"
[ "$(tag)" = TransportOwnershipMismatch ] || fail "deployer observed outside the context's project"

run publish "$own" NAGARE_DEPLOYER=kotei-ci || fail "deployer publish to its repository failed"
[ "$(tag)" = TransportPresent ] || fail "deployer publish did not observe the published image"
grep -q "copy .*docker://$own" "$calls" || fail "deployer publish did not copy to its repository"

if run publish "$own"; then fail "operator published outside the platform repository"; fi
grep -q 'OCI destination differs from the selected project' "$work/err" || fail "operator publish refused for another reason"
! grep -q ' copy ' "$calls" || fail "operator publish reached the registry"

printf '%s' '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{},"layers":[]}' >"$work/manifest"
manifest_digest="$(sha256sum "$work/manifest" 2>/dev/null || shasum -a 256 "$work/manifest")"
manifest_digest="${manifest_digest%% *}"
reference="${own%:*}@sha256:${manifest_digest}"

run_reference() {
  local action="$1" reference="$2"
  : >"$calls"
  jq -nc --arg reference "$reference" --arg digest "$manifest_digest" '
    {version:1,resource:"fixture",kind:"OciImageReferenceArtifact",destination:$reference,expectedDigest:$digest,specDigest:$digest,
      plan:{version:1,resource:"fixture",kind:"OciImageReferenceArtifact",destination:$reference,expectedDigest:$digest,sourceDigest:$digest}}' |
    env -i PATH="$work/bin:$PATH" HOME="$work" TMPDIR="$work" XDG_CONFIG_HOME="$work/config" \
      XDG_STATE_HOME="$work/state" NAGARE_CONTEXT=deployer-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
      NAGARE_DEPLOYER=kotei-ci bash "$script" "$action" >"$work/out" 2>"$work/err"
}

run_reference observe "$reference" || fail "digest reference observation failed"
jq -e --arg identity "oci://$reference" --arg digest "$manifest_digest" \
  '.tag == "TransportPresent" and .contents == [$identity, $digest]' "$work/out" >/dev/null ||
  fail "digest reference observation changed its identity"
if run_reference observe "$own"; then fail "tag-only reference was accepted"; fi
if run_reference publish "$reference"; then fail "digest reference reached the publisher"; fi
[ ! -s "$calls" ] || fail "digest reference publisher ran a registry command"
printf ' ' >>"$work/manifest"
if run_reference observe "$reference"; then fail "digest reference accepted different registry bytes"; fi
rm "$work/manifest"
if run_reference observe "$reference"; then fail "digest reference accepted a missing manifest"; fi

# EP-272: run_batch [VAR=value...] -- DESTINATION...: one observe-batch over
# members r1, r2, ... in order.
run_batch() {
  local -a vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  : >"$calls"
  rm -f "$work/registry"
  { [ "$#" = 0 ] || printf '%s\n' "$@"; } |
    jq -R . | jq -sc --arg d "$digest" --arg s "$archive_digest" \
      '[to_entries[] | {version:1,resource:("r" + ((.key + 1) | tostring)),kind:"OciImageArtifact",destination:.value,expectedDigest:$d,specDigest:$s,archive:null,plan:null}]' |
    env -i PATH="$work/bin:$PATH" HOME="$work" TMPDIR="$work" XDG_CONFIG_HOME="$work/config" \
      XDG_STATE_HOME="$work/state" NAGARE_CONTEXT=deployer-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
      FAKE_DIGEST="$digest" ${vars[@]+"${vars[@]}"} bash "$script" observe-batch >"$work/out" 2>"$work/err"
}

repo=us-west1-docker.pkg.dev/proj/kotei-ci
run_batch NAGARE_DEPLOYER=kotei-ci -- "$repo/a:1" "$repo/b:1" "$repo/c:1" || fail "batch observe failed"
[ "$(grep -c ' login ' "$calls")" = 1 ] || fail "batch logged in more than once"
[ "$(grep ' inspect ' "$calls" | while IFS= read -r line; do printf '%s\n' "${line##*docker://}"; done)" = "$(printf '%s\n' "$repo/a:1" "$repo/b:1" "$repo/c:1")" ] ||
  fail "batch did not inspect each destination once, in request order"
jq -e 'length == 3 and all(.[]; .tag == "TransportMissing")' "$work/out" >/dev/null || fail "batch did not return three observations"
[ "$(jq -r '.[0].contents' "$work/out")" != "$(jq -r '.[2].contents' "$work/out")" ] || fail "batch members shared one absence proof"

run_batch -- "$repo/a:1" "$repo/b:1" || fail "batch of mismatched members failed"
jq -e 'length == 2 and all(.[]; .tag == "TransportOwnershipMismatch")' "$work/out" >/dev/null ||
  fail "batch of mismatched members was not refused per member"
[ ! -s "$calls" ] || fail "batch of mismatched members reached the registry"

if run_batch NAGARE_DEPLOYER=kotei-ci CLOUDSDK_CORE_PROJECT=other -- "$repo/a:1" "$repo/b:1"; then
  fail "batch ran under a refusing guard"
fi
grep -q "does not match the active context's declared project" "$work/err" || fail "batch failed for another reason than the guard"
[ ! -s "$calls" ] || fail "batch reached the registry under a refusing guard"
[ ! -s "$work/out" ] || fail "batch printed observations under a refusing guard"

if run_batch NAGARE_DEPLOYER=kotei-ci -- "$repo/a:1" "$repo/broken:1" "$repo/c:1"; then
  fail "batch with a failing member succeeded"
fi
[ ! -s "$work/out" ] || fail "batch with a failing member printed observations"
grep -q 'artifact r2: observation failed' "$work/err" || fail "batch did not name its failing member"
! grep -q "$repo/c:1" "$calls" || fail "batch observed past its failing member"

run_batch -- || fail "empty batch failed"
[ "$(cat "$work/out")" = "[]" ] || fail "empty batch did not print an empty array"

printf '%s\n' 'deployer artifact transport passed'
