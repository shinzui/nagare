#!/usr/bin/env bash
set -euo pipefail

repo_root="$(pwd)"
work="$(mktemp -d -t nagare-upload-images.XXXXXX)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/config/nagare/contexts" "$work/state" "$work/host" "$work/store/image"
touch "$work/host/flake.nix" "$work/host/host.nix"
printf 'fixture\n' | gzip >"$work/store/image/nagare.raw.tar.gz"

cat >"$work/config/nagare/contexts/labs.env" <<'EOF'
export CLOUDSDK_CORE_PROJECT='labs-project'
export CLOUDSDK_COMPUTE_REGION='us-west1'
export CLOUDSDK_COMPUTE_ZONE='us-west1-a'
export NAGARE_MODE='cloud'
export NAGARE_REGISTRY_HOST='us-west1-docker.pkg.dev'
export NAGARE_ARTIFACT_REGISTRY_ID='nagare'
export NAGARE_BASE_DOMAIN='apps.example.test'
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/nix" <<'EOF'
#!@BASH@
set -eu
printf 'nix NIX_SSHOPTS=%s argv=%s\n' "${NIX_SSHOPTS:-}" "$*" >>"$NAGARE_TEST_LOG"
if [ "${1:-}" = config ]; then
  printf '%s\n' 'system = aarch64-darwin'
elif [ "${1:-}" = store ]; then
  printf '%s\n' '{"trusted":true}'
elif [ "${1:-}" = build ]; then
  if [ "${NAGARE_TEST_BUILD_FAILS:-0}" = 1 ]; then echo 'error: writing to file: No space left on device' >&2; exit 1; fi
  printf '%s\n' "$NAGARE_TEST_STORE_PATH"
elif [ "${1:-}" = eval ]; then
  if [ "${NAGARE_TEST_REFUSE_EVAL:-0}" = 1 ]; then
    echo 'reviewed observation unexpectedly evaluated mutable source' >&2
    exit 98
  fi
  printf '%s' "$NAGARE_TEST_STORE_PATH"
else
  exit 2
fi
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/nagarectl" <<'EOF'
#!@BASH@
printf 'nagarectl argv=%s\n' "$*" >> "$NAGARE_TEST_LOG"
[ "${NAGARE_TEST_ADMITTED:-0}" = 0 ] || { echo 'legacy mutation refused: admitted inventory history' >&2; exit 1; }
EOF
chmod +x "$work/bin/nagarectl"
sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/pulumi" <<'EOF'
#!@BASH@
set -eu
printf 'pulumi %s\n' "$*" >>"$NAGARE_TEST_LOG"
case " $* " in
  *" config get imageBucket "*) printf '%s\n' 'nagare-test-bucket' ;;
esac
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/gsutil" <<'EOF'
#!@BASH@
set -eu
printf 'gsutil %s\n' "$*" >>"$NAGARE_TEST_LOG"
if [ "${1:-}" = -q ] && [ "${2:-}" = stat ]; then
  exit 1
fi
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/gcloud" <<'EOF'
#!@BASH@
set -eu
printf 'gcloud %s\n' "$*" >>"$NAGARE_TEST_LOG"
case " $* " in
  *" storage buckets describe "*) printf '%s\n' 123 ;;
  *" projects describe "*) printf '%s\n' 123 ;;
  *" compute instances describe "*) printf '%s\n' "${NAGARE_TEST_BUILDER_STATUS:-RUNNING}" ;;
  *" compute start-iap-tunnel "*) sleep 30 ;;
  *" compute images describe "*" --format=value(name) "*) exit 1 ;;
  *" compute images describe "*" --format=value(description) "*)
    case "${NAGARE_TEST_IMAGE_DESCRIBE:-}" in
      published) printf '%s\n' 'nagare-content-digest=fixture' ;;
      unstamped) printf '%s\n' 'an image Nagare did not register' ;;
      denied) echo 'PERMISSION_DENIED' >&2; exit 1 ;;
      *) echo 'The resource was not found' >&2; exit 1 ;;
    esac
    ;;
  *" compute images describe "*" --format=value(selfLink) "*)
    printf '%s\n' 'https://www.googleapis.com/compute/v1/projects/labs-project/global/images/nagare-image-fixture'
    ;;
esac
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/nc" <<'EOF'
#!@BASH@
cat >/dev/null
printf 'SSH-2.0-fixture\n'
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/ssh-keyscan" <<'EOF'
#!@BASH@
printf '127.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFixtureHostKey\n'
EOF

sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/ssh" <<'EOF'
#!@BASH@
# NAGARE_TEST_SSH_EXEC=1 stands in for a reachable builder: the remote command runs here.
if [ "${NAGARE_TEST_SSH_EXEC:-0}" = 1 ]; then exec bash -c "${@: -1}"; fi
echo "unexpected ssh fallback: $*" >&2
exit 97
EOF

# Validity, not existence, says a build output exists (EP-279): only listed paths are valid.
sed -e "s|@BASH@|$(command -v bash)|g" >"$work/bin/nix-store" <<'EOF'
#!@BASH@
[ "${1:-}" = --check-validity ] || exit 2
grep -Fqx -- "${2:-}" "$NAGARE_TEST_VALID_PATHS"
EOF

chmod +x "$work/bin/"*
: >"$work/tools.log"

unset CLOUDSDK_CORE_PROJECT CLOUDSDK_COMPUTE_REGION CLOUDSDK_COMPUTE_ZONE
unset NAGARE_BUILDER_PROJECT NAGARE_BUILDER_ZONE NAGARE_BUILDER_INSTANCE
export PATH="$work/bin:$PATH"
export XDG_CONFIG_HOME="$work/config"
export XDG_STATE_HOME="$work/state"
export NAGARE_CONTEXT=labs
export NAGARE_WORKSPACE_ROOT="$repo_root"
export NAGARE_HOST_FLAKE="$work/host"
export NAGARE_TEST_LOG="$work/tools.log"
export NAGARE_TEST_STORE_PATH="$work/store/image"
export NAGARE_TEST_VALID_PATHS="$work/valid-paths"
printf '%s\n' "$NAGARE_TEST_STORE_PATH" > "$NAGARE_TEST_VALID_PATHS"
# A pinned pre-opened tunnel exercises the daemon-facing builder selection
# without making the unit fixture start a real Compute Engine tunnel.
export NIX_BUILDER_TUNNEL_PORT=28157
export NIX_BUILDER_HOST_KEY_B64="$(printf 'ssh-ed25519 fixture-key\n' | base64 | tr -d '\n')"

if NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=host \
  bash scripts/upload-images.sh --dry-run >"$work/reentry.out" 2>"$work/reentry.err"; then
  echo "upload-images accepted the wrong inventory adapter child" >&2
  exit 1
fi
grep -q 'requires the artifact adapter child marker' "$work/reentry.err"

NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
  bash scripts/upload-images.sh --dry-run >"$work/artifact-child.out"
grep -q '^context: labs$' "$work/artifact-child.out"

reviewed_path_digest="$(printf '%s' "$NAGARE_TEST_STORE_PATH" | shasum -a 256 | awk '{print $1}')"
NAGARE_TEST_REFUSE_EVAL=1 NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
  NAGARE_ARTIFACT_DESTINATION="$NAGARE_TEST_STORE_PATH" \
  NAGARE_ARTIFACT_EXPECTED_DIGEST="$reviewed_path_digest" \
  bash scripts/upload-images.sh --inspect-build >"$work/inspect-build.out"
grep -Fqx "$(printf 'nagare-build\tpresent\t%s\t%s' "$NAGARE_TEST_STORE_PATH" "$reviewed_path_digest")" "$work/inspect-build.out"
if NAGARE_TEST_REFUSE_EVAL=1 NAGARE_ARTIFACT_DESTINATION="$NAGARE_TEST_STORE_PATH" \
  NAGARE_ARTIFACT_EXPECTED_DIGEST=wrong \
  bash scripts/upload-images.sh --inspect-build >"$work/wrong-digest.out" 2>"$work/wrong-digest.err"; then
  echo 'reviewed build observation accepted a mismatched path digest' >&2
  exit 1
fi
grep -Fq 'output path digest differs from the review' "$work/wrong-digest.err"
NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
  NAGARE_ARTIFACT_DESTINATION="$NAGARE_TEST_STORE_PATH" \
  NAGARE_ARTIFACT_EXPECTED_DIGEST="$reviewed_path_digest" \
  bash scripts/upload-images.sh --build-only >"$work/build-only.out"
grep -Fqx "$(printf 'nagare-build\tpresent\t%s\t%s' "$NAGARE_TEST_STORE_PATH" "$reviewed_path_digest")" "$work/build-only.out"
bash scripts/upload-images.sh --describe-build >"$work/describe-build.out"
tarball_digest="$(shasum -a 256 "$NAGARE_TEST_STORE_PATH/nagare.raw.tar.gz" | awk '{print $1}')"
grep -Fqx "$(printf 'nagare-image\t%s\tnagare-image-image\t%s' "$NAGARE_TEST_STORE_PATH" "$tarball_digest")" "$work/describe-build.out"
# Inspecting a remote output must not start a stopped builder or call absence
# when the transport cannot observe it. Exercise the real proxy separately.
printf '#!/usr/bin/env bash\nexit 97\n' > "$work/bin/socat"
chmod +x "$work/bin/socat"
if NAGARE_TEST_BUILDER_STATUS=TERMINATED bash scripts/nix-builder-proxy.sh labs-project us-west1-a fixture-builder --read-only > "$work/proxy.out" 2> "$work/proxy.err"; then
  echo 'read-only proxy accepted stopped builder' >&2; exit 1
fi
grep -q 'refusing implicit start' "$work/proxy.err"
if grep -q 'compute instances start' "$work/tools.log"; then
  echo 'read-only proxy started builder' >&2; exit 1
fi
unavailable_path="$work/unavailable-remote-output"
unavailable_digest="$(printf '%s' "$unavailable_path" | shasum -a 256 | awk '{print $1}')"
if NAGARE_ARTIFACT_DESTINATION="$unavailable_path" NAGARE_ARTIFACT_EXPECTED_DIGEST="$unavailable_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/unavailable.out" 2> "$work/unavailable.err"; then
  echo 'failed image inspection became confirmed absence' >&2; exit 1
fi
grep -q 'failed transport is not absence' "$work/unavailable.err"
# A build output collected everywhere has still been built when its stamped image
# exists, and that answer needs no builder. An unstamped image proves nothing, and
# a failed read of the image is not absence.
NAGARE_TEST_IMAGE_DESCRIBE=published NAGARE_ARTIFACT_DESTINATION="$unavailable_path" NAGARE_ARTIFACT_EXPECTED_DIGEST="$unavailable_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/published.out"
grep -Fqx "$(printf 'nagare-build\tpresent\t%s\t%s' "$unavailable_path" "$unavailable_digest")" "$work/published.out"
if NAGARE_TEST_IMAGE_DESCRIBE=unstamped NAGARE_ARTIFACT_DESTINATION="$unavailable_path" NAGARE_ARTIFACT_EXPECTED_DIGEST="$unavailable_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/unstamped.out" 2> "$work/unstamped.err"; then
  echo 'an unstamped image proved a build output' >&2; exit 1
fi
if NAGARE_TEST_IMAGE_DESCRIBE=denied NAGARE_ARTIFACT_DESTINATION="$unavailable_path" NAGARE_ARTIFACT_EXPECTED_DIGEST="$unavailable_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/denied.out" 2> "$work/denied.err"; then
  echo 'a failed image read became an answer' >&2; exit 1
fi
grep -q 'failed transport is not absence' "$work/denied.err"
# A build that failed part-way can leave a directory at its output path on the builder.
# It is not a valid store path and holds no image: inspection says missing, so the next
# plan builds again, and a failed build does not fall back to it (EP-279, ep279).
leftover="$work/leftover-remote-output"; mkdir -p "$leftover"
leftover_digest="$(printf '%s' "$leftover" | shasum -a 256 | awk '{print $1}')"
NAGARE_TEST_SSH_EXEC=1 NAGARE_ARTIFACT_DESTINATION="$leftover" NAGARE_ARTIFACT_EXPECTED_DIGEST="$leftover_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/leftover.out"
grep -Fqx "$(printf 'nagare-build\tmissing\t%s\t%s' "$leftover" "$leftover_digest")" "$work/leftover.out"
printf '%s\n' "$leftover" >> "$NAGARE_TEST_VALID_PATHS"
NAGARE_TEST_SSH_EXEC=1 NAGARE_ARTIFACT_DESTINATION="$leftover" NAGARE_ARTIFACT_EXPECTED_DIGEST="$leftover_digest" \
  bash scripts/upload-images.sh --inspect-build > "$work/valid-remote.out"
grep -Fqx "$(printf 'nagare-build\tpresent\t%s\t%s' "$leftover" "$leftover_digest")" "$work/valid-remote.out"
printf '%s\n' "$NAGARE_TEST_STORE_PATH" > "$NAGARE_TEST_VALID_PATHS"
if NAGARE_TEST_SSH_EXEC=1 NAGARE_TEST_BUILD_FAILS=1 NAGARE_TEST_STORE_PATH="$leftover" \
  NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
  NAGARE_ARTIFACT_DESTINATION="$leftover" NAGARE_ARTIFACT_EXPECTED_DIGEST="$leftover_digest" \
  bash scripts/upload-images.sh --build-only > "$work/leftover-build.out" 2> "$work/leftover-build.err"; then
  echo 'a failed build was taken from its leftover output directory' >&2; exit 1
fi
grep -q 'No space left on device' "$work/leftover-build.err"
if grep -q 'using builder upload' "$work/leftover-build.err"; then
  echo 'a failed build fell back to an invalid builder output' >&2; exit 1
fi
grep -q -- '--read-only$' "$XDG_STATE_HOME/nagare/labs/nix-builder/ssh_config_read_only"
grep -q -- '--no-update-lock-file' "$work/tools.log"
if grep -Eq 'gsutil cp|compute images create' "$work/tools.log"; then
  printf 'reviewed build prerequisite published an image\n' >&2
  exit 1
fi

same_output="$(bash scripts/upload-images.sh --dry-run)"
grep -q '^context: labs$' <<<"$same_output"
grep -q '^local system: aarch64-darwin$' <<<"$same_output"
grep -q '^target system: x86_64-linux$' <<<"$same_output"
grep -q '^builder URI: ssh-ng://builder@nagare-builder-labs$' <<<"$same_output"
grep -q '^builder project: labs-project$' <<<"$same_output"
grep -q '^builder zone: us-west1-a$' <<<"$same_output"
grep -q '^builder instance: nix-builder-x86$' <<<"$same_output"
grep -q '^builder build transport: pinned IAP loopback tunnel$' <<<"$same_output"
grep -q '^shared builder exception: no$' <<<"$same_output"

builder_dir="$work/state/nagare/labs/nix-builder"
test "$(stat -c '%a' "$builder_dir")" = 700
test "$(stat -c '%a' "$builder_dir/ssh_config")" = 600
test "$(stat -c '%a' "$builder_dir/builders")" = 600
grep -q 'ProxyCommand.*"labs-project".*"us-west1-a".*"nix-builder-x86"' "$builder_dir/ssh_config"
grep -q '^ssh-ng://builder@nagare-builder-labs x86_64-linux ' "$builder_dir/builders"

if NAGARE_BUILDER_PROJECT=shared-project bash scripts/upload-images.sh --dry-run \
  >"$work/foreign.out" 2>"$work/foreign.err"; then
  echo "foreign builder unexpectedly passed without acknowledgement" >&2
  exit 1
fi
grep -q "repeat with --allow-shared-builder 'shared-project'" "$work/foreign.err"

shared_output="$(NAGARE_BUILDER_PROJECT=shared-project \
  bash scripts/upload-images.sh --allow-shared-builder shared-project --dry-run)"
grep -q '^builder project: shared-project$' <<<"$shared_output"
grep -q '^shared builder exception: yes (shared-project)$' <<<"$shared_output"
grep -q 'ProxyCommand.*"shared-project".*"us-west1-a".*"nix-builder-x86"' "$builder_dir/ssh_config"

: >"$work/tools.log"
if NAGARE_TEST_ADMITTED=1 bash scripts/upload-images.sh >"$work/admitted.out" 2>"$work/admitted.err"; then
  echo "legacy direct publish ran on an admitted context" >&2
  exit 1
fi
grep -q 'nagarectl argv=inventory guard-legacy upload-images' "$work/tools.log"
if grep -Eq '^(nix|gsutil|gcloud|pulumi) ' "$work/tools.log"; then
  echo "refused legacy publish still built or published" >&2
  exit 1
fi
: >"$work/tools.log"
bash scripts/upload-images.sh >"$work/real.out" 2>"$work/real.err"
grep -q 'nagarectl argv=inventory guard-legacy upload-images' "$work/tools.log"
grep -q '^builder project: labs-project$' "$work/real.err"
grep -q 'nix NIX_SSHOPTS= argv=build --builders ssh-ng://builder@localhost:28157 x86_64-linux /etc/nix/builder_ed25519 4 1 big-parallel,benchmark,kvm - .* --print-out-paths --no-link .#packages.x86_64-linux.nagare-image --no-update-lock-file$' "$work/tools.log"
if grep -q '/etc/nix/machines' "$work/tools.log"; then
  echo "ambient Nix builders leaked into the host-image invocation" >&2
  exit 1
fi
if grep -q 'gsutil mb' "$work/tools.log"; then
  echo "upload-images.sh attempted to claim the inventory-owned image bucket" >&2
  exit 1
fi

# The default path opens its own IAP tunnel and pins the key returned through
# that exact tunnel, so the Nix daemon can reach a builder without user SSH
# configuration.
unset NIX_BUILDER_TUNNEL_PORT NIX_BUILDER_HOST_KEY_B64
: >"$work/tools.log"
NAGARE_INVENTORY_TRANSACTION=tx-test NAGARE_INVENTORY_ADAPTER_CHILD=artifact \
  NAGARE_ARTIFACT_DESTINATION="$NAGARE_TEST_STORE_PATH" \
  NAGARE_ARTIFACT_EXPECTED_DIGEST="$reviewed_path_digest" \
  bash scripts/upload-images.sh --build-only >"$work/automatic-tunnel.out"
grep -q 'compute start-iap-tunnel' "$work/tools.log"
grep -q 'nix NIX_SSHOPTS= argv=build --builders ssh-ng://builder@localhost:[0-9]* x86_64-linux /etc/nix/builder_ed25519 4 1 big-parallel,benchmark,kvm - .* --print-out-paths --no-link .#packages.x86_64-linux.nagare-image --no-update-lock-file$' "$work/tools.log"
grep -Fqx "$(printf 'nagare-build\tpresent\t%s\t%s' "$NAGARE_TEST_STORE_PATH" "$reviewed_path_digest")" "$work/automatic-tunnel.out"

printf '%s\n' 'upload-images builder confinement tests passed'
