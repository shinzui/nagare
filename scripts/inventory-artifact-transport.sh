#!/usr/bin/env bash
# Narrow typed transport for the artifact inventory adapter. The Haskell
# adapter owns planning, identity and recovery; this script only observes or
# publishes the exact destination/digest in the canonical request on stdin.
set -euo pipefail

if [ "${NAGARE_INVENTORY_ADAPTER_CHILD:-}" != "artifact" ]; then
  echo "artifact transport requires the artifact adapter child marker" >&2
  exit 2
fi

action="${1:-}"
case "${action}" in observe|observe-batch|publish) ;; *) echo "usage: $0 {observe|observe-batch|publish}" >&2; exit 2 ;; esac

# Parse and validate one canonical request into the per-request globals. It
# assigns every one of them on each call, so a batch member never sees the
# previous member's values.
load_request() {
  request="$1"
  version="$(jq -er '.version' <<<"${request}")"
  kind="$(jq -er '.kind' <<<"${request}")"
  destination="$(jq -er '.destination' <<<"${request}")"
  expected="$(jq -er '.expectedDigest' <<<"${request}")"
  source_digest="$(jq -er '.specDigest' <<<"${request}")"
  archive="$(jq -r '.archive // empty' <<<"${request}")"
  if [ "${version}" != 1 ] && { [ "${version}" != 2 ] || [ "${kind}" != BuildJobArtifact ]; }; then
    echo "unsupported artifact transport version" >&2; exit 2
  fi
  [[ "${expected}" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid expected artifact digest" >&2; exit 2; }
  [[ "${source_digest}" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid source artifact digest" >&2; exit 2; }
}

if [ "${action}" = observe-batch ]; then
  batch="$(cat)"
  jq -e 'type == "array"' <<<"${batch}" >/dev/null || { echo "artifact observe-batch requires a JSON array of requests" >&2; exit 2; }
else
  load_request "$(cat)"
fi
if [ "${action}" = publish ]; then
  jq -e '
    .plan.version == 1
    and .plan.resource == .resource
    and .plan.kind == .kind
    and .plan.destination == .destination
    and .plan.expectedDigest == .expectedDigest
    and .plan.sourceDigest == .specDigest
  ' <<<"${request}" >/dev/null || { echo "artifact publication differs from the reviewed plan" >&2; exit 2; }
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
# shellcheck source=lib/target.sh
# Artifact observation and publication need the context guard, never a Pulumi
# stack. Local target loading otherwise selects or initializes one per call.
export NAGARE_SKIP_PULUMI_STACK_SELECT=1
source "${script_dir}/lib/target.sh"
# shellcheck source=lib/local-registry.sh
source "${script_dir}/lib/local-registry.sh"

# Where a cloud app image may live. A delegated deployer publishes to its
# delegation's own repository in the project, not the platform repository its
# context names; admission holds it to that repository.
if [ -n "${NAGARE_DEPLOYER:-}" ]; then
  app_image_prefix="${NAGARE_REGISTRY_HOST}/${TARGET_PROJECT}"
else
  app_image_prefix="${NAGARE_REGISTRY_PREFIX:-}"
fi

# EP-272: per process, the cloud guard runs once, before the first cloud OCI
# member's ownership check, and the registry login once, before its first
# registry read. One EXIT trap removes the private directory the login made and,
# for a batch, names the member that failed.
guard_passed=false
observe_private_dir=""
observe_authfile=""
batch_dir=""
batch_resource=""
on_exit() {
  local status=$?
  if [ "${status}" -ne 0 ] && [ -n "${batch_resource}" ]; then
    echo "artifact ${batch_resource}: observation failed" >&2
  fi
  if [ -n "${observe_private_dir}" ]; then rm -rf "${observe_private_dir}"; fi
  if [ -n "${batch_dir}" ]; then rm -rf "${batch_dir}"; fi
}
trap on_exit EXIT

require_guard_once() {
  if "${guard_passed}"; then return 0; fi
  _require_target_project || exit 1
  guard_passed=true
}

registry_authfile_once() {
  if [ -n "${observe_authfile}" ]; then return 0; fi
  observe_private_dir="$(mktemp -d "${TMPDIR:-/tmp}/nagare-artifact-observe.XXXXXX")"
  chmod 700 "${observe_private_dir}"
  gcloud auth print-access-token | skopeo login --username oauth2accesstoken \
    --password-stdin --authfile "${observe_private_dir}/auth.json" "${NAGARE_REGISTRY_HOST}" >/dev/null || exit 1
  observe_authfile="${observe_private_dir}/auth.json"
}

# SHA-256 of a file, or of standard input with no argument, as 64 hex
# characters. GNU coreutils' sha256sum where it exists (a Linux deployer image
# has no shasum and no awk, EP-248), otherwise shasum.
sha256_of() {
  local sum
  if command -v sha256sum >/dev/null 2>&1; then sum="$(sha256sum "$@")"; else sum="$(shasum -a 256 "$@")"; fi
  printf '%s\n' "${sum%% *}"
}

absence_digest() {
  local value
  value="$(printf 'artifact-absence:%s:%s' "${kind}" "${destination}" | sha256_of)"
  printf '%s' "${value}"
}

emit_missing() {
  jq -nc --arg digest "$(absence_digest)" '{tag:"TransportMissing",contents:$digest}'
}

emit_present() {
  local digest="${2#sha256:}"
  [[ "${digest}" =~ ^[0-9a-f]{64}$ ]] || { echo "invalid observed artifact digest" >&2; return 2; }
  jq -nc --arg physical "$1" --arg digest "${digest}" '{tag:"TransportPresent",contents:[$physical,$digest]}'
}

emit_owner_mismatch() {
  jq -nc --arg physical "$1" --arg reason "$2" '{tag:"TransportOwnershipMismatch",contents:[$physical,$reason]}'
}

observe_gce_image() {
  local project name output description actual
  IFS=/ read -r projects project global images name extra <<<"${destination}"
  if [ "${projects:-}" != projects ] || [ "${global:-}" != global ] || [ "${images:-}" != images ] || [ -z "${project:-}" ] || [ -z "${name:-}" ] || [ -n "${extra:-}" ]; then
    echo "invalid GCE image destination: ${destination}" >&2
    return 2
  fi
  if [ "${project}" != "${TARGET_PROJECT}" ]; then
    emit_owner_mismatch "gce://${destination}" "destination project ${project} differs from active project ${TARGET_PROJECT}"
    return
  fi
  if ! output="$(gcloud --project="${project}" compute images describe "${name}" --format=json 2>&1)"; then
    if grep -Eqi 'not found|was not found' <<<"${output}"; then emit_missing; return; fi
    printf '%s\n' "${output}" >&2
    return 1
  fi
  description="$(jq -er '.description // ""' <<<"${output}")"
  actual="$(sed -n 's/^nagare-content-digest=//p' <<<"${description}" | tail -n 1)"
  if [ -z "${actual}" ]; then
    emit_owner_mismatch "gce://${destination}" "image has no Nagare content-digest ownership stamp"
  else
    emit_present "gce://${destination}" "${actual}"
  fi
}

observe_oci_image() {
  local output status
  local tls_args=()
  local auth_args=()
  local reference=false
  if [ "${kind}" = OciImageReferenceArtifact ]; then
    reference=true
    if [[ "${destination}" != *@sha256:"${expected}" || "${source_digest}" != "${expected}" ]]; then
      echo "OCI reference differs from the reviewed manifest digest" >&2
      return 2
    fi
  fi
  if [ "${NAGARE_MODE:-cloud}" = local ]; then
    if "${reference}" && [[ "${destination}" != "${NAGARE_REGISTRY_HOST:?}/"* ]]; then
      emit_owner_mismatch "oci://${destination}" "registry destination differs from the selected context"
      return
    fi
    # Inside the cluster (a hosted deployer, EP-248) the registry is reached
    # directly; the docker exec read is only for a workstation whose port
    # 5000 macOS AirPlay may own.
    if [ "${NAGARE_REGISTRY_HOST:-}" = k3d-registry.localhost:5000 ] && [ -z "${KUBERNETES_SERVICE_HOST:-}" ]; then
      if "${reference}"; then
        local repository="${destination#"${NAGARE_REGISTRY_HOST}/"}"
        repository="${repository%@sha256:*}"
        [[ "${repository}" =~ ^[a-z0-9][a-z0-9._/-]*$ && "${repository}" != *..* ]] || return 2
        observe_oci_reference docker exec k3d-registry.localhost wget -q -O - \
          --header='Accept: application/vnd.oci.image.manifest.v1+json' \
          "http://localhost:5000/v2/${repository}/manifests/sha256:${expected}"
        return
      fi
      if output="$(nagare_local_registry_digest "$destination")"; then
        emit_present "oci://${destination}" "$output"
        return
      else
        status=$?
        if [ "$status" -eq 4 ]; then emit_missing; return; fi
        return "$status"
      fi
    fi
    tls_args+=(--tls-verify=false)
  else
    require_guard_once
    case "${destination}" in
      "${app_image_prefix}/"*) ;;
      *) emit_owner_mismatch "oci://${destination}" "registry destination differs from the selected project"; return ;;
    esac
    registry_authfile_once
    auth_args=(--authfile "${observe_authfile}")
  fi
  if "${reference}"; then
    observe_oci_reference skopeo inspect --raw "${tls_args[@]}" "${auth_args[@]}" "docker://${destination}"
    return
  fi
  if ! output="$(skopeo inspect "${tls_args[@]}" "${auth_args[@]}" --format '{{.Digest}}' "docker://${destination}" 2>&1)"; then
    if grep -Eqi 'manifest unknown|name unknown|not found' <<<"${output}"; then emit_missing; return; fi
    printf '%s\n' "${output}" >&2
    return 1
  fi
  emit_present "oci://${destination}" "$(tail -n 1 <<<"${output}")"
}

observe_oci_reference() (
  local private_dir bytes
  umask 077
  private_dir="$(mktemp -d "${TMPDIR:-/tmp}/nagare-oci-reference.XXXXXX")"
  trap 'rm -rf "${private_dir}"' EXIT
  if ! "$@" | head -c 4194305 >"${private_dir}/manifest"; then
    echo "reviewed OCI manifest is unavailable" >&2
    return 1
  fi
  bytes="$(wc -c <"${private_dir}/manifest")"
  if [ "${bytes}" -gt 4194304 ] || [ "$(sha256_of "${private_dir}/manifest")" != "${expected}" ]; then
    echo "registry manifest bytes differ from the reviewed digest" >&2
    return 1
  fi
  if ! jq -e '
    .schemaVersion == 2
    and (.mediaType // "application/vnd.oci.image.manifest.v1+json") == "application/vnd.oci.image.manifest.v1+json"
    and (.config | type == "object")
    and (.layers | type == "array")
  ' "${private_dir}/manifest" >/dev/null; then
    echo "reviewed OCI reference must identify a single-platform image manifest" >&2
    return 1
  fi
  emit_present "oci://${destination}" "${expected}"
)

observe_gcs_object() {
  local output actual
  case "${destination}" in gs://*) ;; *) echo "invalid GCS object destination: ${destination}" >&2; return 2 ;; esac
  if ! output="$(gsutil stat "${destination}" 2>&1)"; then
    if grep -Eqi 'not found|No URLs matched' <<<"${output}"; then emit_missing; return; fi
    printf '%s\n' "${output}" >&2
    return 1
  fi
  actual="$(sed -n 's/^[[:space:]]*x-goog-meta-nagare-content-digest:[[:space:]]*//p' <<<"${output}" | tail -n 1)"
  if [ -z "${actual}" ]; then
    emit_owner_mismatch "gcs://${destination#gs://}" "object has no Nagare content-digest ownership metadata"
  else
    emit_present "gcs://${destination#gs://}" "${actual}"
  fi
}

kubeconfig_destination() {
  local root="${XDG_CONFIG_HOME:-${HOME}/.config}"
  printf '%s/nagare/kubeconfigs/%s.yaml' "${root}" "${NAGARE_CONTEXT}"
}

observe_kubeconfig() {
  [ "${destination}" = "$(kubeconfig_destination)" ] || {
    echo "kubeconfig destination differs from the selected context" >&2; return 2;
  }
  [ ! -L "${destination}" ] || { echo "refusing symlink kubeconfig destination" >&2; return 2; }
  if [ ! -e "${destination}" ]; then emit_missing; return; fi
  [ -f "${destination}" ] || { echo "kubeconfig destination is not a regular file" >&2; return 2; }
  local actual
  actual="$(sha256_of "${destination}")"
  emit_present "kubeconfig://${destination}" "${actual}"
}

publish_kubeconfig() (
  [ "${destination}" = "$(kubeconfig_destination)" ] || {
    echo "kubeconfig destination differs from the selected context" >&2; return 2;
  }
  [ -n "${archive}" ] && [[ "${archive}" = /* ]] && [ -f "${archive}" ] && [ ! -L "${archive}" ] || {
    echo "reviewed prepared kubeconfig is missing or invalid" >&2; return 2;
  }
  [ ! -L "${destination}" ] || { echo "refusing symlink kubeconfig destination" >&2; return 2; }
  local actual parent temporary
  actual="$(sha256_of "${archive}")"
  [ "${actual}" = "${expected}" ] && [ "${source_digest}" = "${expected}" ] || {
    echo "prepared kubeconfig differs from the reviewed digest" >&2; return 2;
  }
  parent="$(dirname "${destination}")"
  mkdir -p "${parent}"
  chmod 0700 "${parent}"
  temporary="$(mktemp "${destination}.tmp.XXXXXX")"
  trap 'rm -f "${temporary}"' EXIT
  cp "${archive}" "${temporary}"
  chmod 0600 "${temporary}"
  actual="$(sha256_of "${temporary}")"
  [ "${actual}" = "${expected}" ] || { echo "staged kubeconfig digest changed" >&2; return 2; }
  mv "${temporary}" "${destination}"
)

observe_build_job() {
  local output marker status path digest
  [[ "${destination}" = /* ]] || { echo "build destination must be absolute" >&2; return 2; }
  output="$(NAGARE_ARTIFACT_DESTINATION="${destination}" \
    NAGARE_ARTIFACT_EXPECTED_DIGEST="${expected}" \
    bash "${script_dir}/upload-images.sh" --inspect-build --require-read-only)"
  IFS=$'\t' read -r marker status path digest <<<"${output}"
  [ "${marker}" = nagare-build ] && [ "${path}" = "${destination}" ] && [ "${digest}" = "${expected}" ] || {
    echo "build observation differs from the reviewed output" >&2; return 2;
  }
  case "${status}" in
    present) emit_present "build-job://${destination}" "${digest}" ;;
    missing) emit_missing ;;
    *) echo "invalid build observation status" >&2; return 2 ;;
  esac
}

load_local_substrate() {
  [ "${NAGARE_MODE:-cloud}" = local ] || { echo "local substrate requires local mode" >&2; return 2; }
  [ -n "${archive}" ] && [[ "${archive}" = /* ]] && [ -f "${archive}" ] && [ ! -L "${archive}" ] || {
    echo "reviewed local substrate specification is missing" >&2; return 2;
  }
  local actual
  actual="$(sha256_of "${archive}")"
  [ "${actual}" = "${source_digest}" ] && [ "${actual}" = "${expected}" ] || {
    echo "local substrate specification differs from the reviewed digest" >&2; return 2;
  }
  jq -e '
    .version == 1
    and .cluster == "nagare-local"
    and .registry == "registry.localhost"
    and .registryHost == "k3d-registry.localhost:5000"
    and .registryPort == "0.0.0.0:5000"
    and .k3sImage == "rancher/k3s:v1.34.6-k3s1"
    and .httpPort == "80:80@loadbalancer"
    and .httpsPort == "443:443@loadbalancer"
    and .k3sArg == "--disable=traefik@server:0"
  ' "${archive}" >/dev/null || { echo "local substrate specification is unsupported" >&2; return 2; }
  [ "${NAGARE_REGISTRY_HOST:-}" = "$(jq -r .registryHost "${archive}")" ] || {
    echo "local registry differs from the selected context" >&2; return 2;
  }
}

observe_local_registry() {
  load_local_substrate
  [ "${destination}" = "$(jq -r .registryHost "${archive}")" ] || {
    echo "local registry destination differs from the reviewed specification" >&2; return 2;
  }
  local observed matched count port host_ip mappings
  observed="$(k3d registry list -o json)"
  jq -e 'type == "array"' <<<"${observed}" >/dev/null || { echo "invalid k3d registry listing" >&2; return 2; }
  matched="$(jq -c --arg name "k3d-$(jq -r .registry "${archive}")" \
    '[.[] | select((.host // .name) == $name)]' <<<"${observed}")"
  count="$(jq 'length' <<<"${matched}")"
  if [ "${count}" = 0 ]; then emit_missing; return; fi
  if [ "${count}" != 1 ]; then emit_owner_mismatch "k3d-registry://${destination}" "multiple matching local registries"; return; fi
  mappings="$(jq -r '.[0].portMappings["5000/tcp"] // [] | length' <<<"${matched}")"
  port="$(jq -r '.[0].portMappings["5000/tcp"][0].HostPort // .[0].expose.binding.HostPort // .[0].expose.Binding.HostPort // .[0].expose.binding.hostPort // empty' <<<"${matched}")"
  host_ip="$(jq -r '.[0].portMappings["5000/tcp"][0].HostIp // .[0].expose.binding.HostIp // .[0].expose.binding.HostIP // .[0].expose.Binding.HostIp // .[0].expose.Binding.HostIP // empty' <<<"${matched}")"
  if { [ "${mappings}" != 0 ] && [ "${mappings}" != 1 ]; } \
    || [ "${port}" != 5000 ] || [ "${host_ip}" != "0.0.0.0" ]; then
    emit_owner_mismatch "k3d-registry://${destination}" "local registry port binding differs from the reviewed specification"
    return
  fi
  emit_present "k3d-registry://${destination}" "${expected}"
}

observe_local_cluster() {
  load_local_substrate
  [ "${destination}" = "$(jq -r .cluster "${archive}")" ] || {
    echo "local cluster destination differs from the reviewed specification" >&2; return 2;
  }
  local observed matched count server_identity
  observed="$(k3d cluster list -o json)"
  jq -e 'type == "array"' <<<"${observed}" >/dev/null || { echo "invalid k3d cluster listing" >&2; return 2; }
  matched="$(jq -c --arg name "${destination}" '[.[] | select(.name == $name)]' <<<"${observed}")"
  count="$(jq 'length' <<<"${matched}")"
  if [ "${count}" = 0 ]; then emit_missing; return; fi
  if [ "${count}" != 1 ]; then emit_owner_mismatch "k3d-cluster://${destination}" "multiple matching local clusters"; return; fi
  if ! jq -e --arg server "k3d-${destination}-server-0" '
    .[0].serversCount == 1
    and .[0].serversRunning == 1
    and .[0].hasLoadbalancer == true
    and ([.[0].nodes[] | select(.role == "server" and .name == $server
      and .State.Running == true)] | length) == 1
    and ([.[0].nodes[] | select(.role == "loadbalancer") | .portMappings
      | ((.["80/tcp"] // .["80"] // []) + (.["443/tcp"] // .["443"] // []))
      | .[].HostPort] | sort) == ["443", "80"]
  ' <<<"${matched}" >/dev/null; then
    emit_owner_mismatch "k3d-cluster://${destination}" "local cluster identity or port mapping differs from the reviewed specification"
    return
  fi
  server_identity="$(docker inspect --type container "k3d-${destination}-server-0")" || {
    echo "local cluster server container cannot be inspected" >&2; return 2;
  }
  if ! jq -e --arg cluster "${destination}" --arg digest "${expected}" '
    length == 1
    and .[0].State.Running == true
    and .[0].Config.Labels["k3d.cluster"] == $cluster
    and .[0].Config.Labels["k3d.role"] == "server"
    and .[0].Config.Labels["nagare.bootstrap.digest"] == $digest
  ' <<<"${server_identity}" >/dev/null; then
    emit_owner_mismatch "k3d-cluster://${destination}" "local cluster server digest label differs from the reviewed specification"
    return
  fi
  emit_present "k3d-cluster://${destination}" "${expected}"
}

observe() {
  case "${kind}" in
    GceImageArtifact) observe_gce_image ;;
    OciImageArtifact) observe_oci_image ;;
    OciImageReferenceArtifact) observe_oci_image ;;
    GcsImageObjectArtifact) observe_gcs_object ;;
    KubeconfigArtifact) observe_kubeconfig ;;
    BuildJobArtifact) observe_build_job ;;
    LocalRegistryArtifact) observe_local_registry ;;
    LocalClusterArtifact) observe_local_cluster ;;
    *) echo "artifact kind ${kind} has no production transport" >&2; return 2 ;;
  esac
}

publish_oci_archive() (
  [ -n "${archive}" ] && [[ "${archive}" = /* ]] && [ -s "${archive}" ] || {
    echo "reviewed OCI archive is missing or is not an absolute file" >&2
    return 2
  }
  if [ "${NAGARE_MODE:-cloud}" = local ]; then
    case "${destination}" in
      "${NAGARE_REGISTRY_HOST}/"*) ;;
      *) echo "OCI destination differs from the selected local registry" >&2; return 2 ;;
    esac
  else
    _require_target_project
    case "${destination}" in
      "${app_image_prefix}/"*) ;;
      *) echo "OCI destination differs from the selected project" >&2; return 2 ;;
    esac
  fi
  actual_source="$(sha256_of "${archive}")"
  [ "${actual_source}" = "${source_digest}" ] || {
    echo "OCI archive differs from the reviewed source digest" >&2
    return 2
  }
  private_dir="$(mktemp -d "${TMPDIR:-/tmp}/nagare-app-image.XXXXXX")"
  chmod 700 "${private_dir}"
  trap 'rm -rf "${private_dir}"' EXIT
  policy="${private_dir}/policy.json"
  printf '%s\n' '{"default":[{"type":"insecureAcceptAnything"}]}' >"${policy}"
  chmod 600 "${policy}"
  source_manifest="$(skopeo --policy "${policy}" inspect --format '{{.Digest}}' "docker-archive:${archive}")"
  [ "${source_manifest}" = "sha256:${expected}" ] || {
    echo "OCI archive manifest differs from the reviewed digest" >&2
    return 2
  }
  tls_args=()
  auth_args=()
  if [ "${NAGARE_MODE:-cloud}" = local ]; then
    tls_args=(--dest-tls-verify=false)
  else
    gcloud auth print-access-token | skopeo login --username oauth2accesstoken \
      --password-stdin --authfile "${private_dir}/auth.json" "${NAGARE_REGISTRY_HOST}" >/dev/null
    auth_args=(--authfile "${private_dir}/auth.json")
  fi
  wire_destination="${destination}"
  if [ "${NAGARE_MODE:-cloud}" = local ] && [ "${NAGARE_REGISTRY_HOST:-}" = k3d-registry.localhost:5000 ] \
      && [ -n "${NAGARE_LOCAL_REGISTRY_FORWARD:-}" ]; then
    [[ "${NAGARE_LOCAL_REGISTRY_FORWARD}" =~ ^127\.0\.0\.1:([0-9]{1,5})$ ]] \
      && [ "${BASH_REMATCH[1]}" -ge 1 ] && [ "${BASH_REMATCH[1]}" -le 65535 ] || {
      echo "local registry forward must be a loopback host and port" >&2
      return 2
    }
    wire_destination="${NAGARE_LOCAL_REGISTRY_FORWARD}/${destination#"${NAGARE_REGISTRY_HOST}/"}"
  fi
  skopeo --policy "${policy}" copy --preserve-digests "${tls_args[@]}" "${auth_args[@]}" \
    "docker-archive:${archive}" "docker://${wire_destination}" >&2
)

# EP-237: publish a release image from its OCI layout in the binary cache. The
# fetch uses a private store, so an operator needs no trusted key or cache
# configuration: the reviewed digest is the integrity check, skopeo inspect binds
# the manifest to it, and skopeo copy refuses any blob that manifest does not
# name. Exit 3 means nothing reached the registry; nothing here ever compiles.
publish_oci_layout() (
  local cache="${NAGARE_RELEASE_IMAGE_CACHE:-https://shinzui.cachix.org}"
  [[ "${archive}" =~ ^/nix/store/[0-9a-z]{32}-[A-Za-z0-9._+-]+-oci$ ]] || {
    echo "reviewed release image layout is not a store path: ${archive}" >&2
    return 3
  }
  if [ "${NAGARE_MODE:-cloud}" = local ]; then
    case "${destination}" in
      "${NAGARE_REGISTRY_HOST}/"*) ;;
      *) echo "release image destination differs from the selected local registry" >&2; return 3 ;;
    esac
  else
    _require_target_project
    case "${destination}" in
      "${NAGARE_REGISTRY_PREFIX}/"*) ;;
      *) echo "release image destination differs from the selected project" >&2; return 3 ;;
    esac
  fi
  # Nix refuses a store under a symlink, and macOS's TMPDIR and /tmp are both under one.
  private_dir="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/nagare-release-image.XXXXXX")" && pwd -P)"
  chmod 700 "${private_dir}"
  trap 'chmod -R u+w "${private_dir}" 2>/dev/null; rm -rf "${private_dir}"' EXIT
  policy="${private_dir}/policy.json"
  printf '%s\n' '{"default":[{"type":"insecureAcceptAnything"}]}' >"${policy}"
  layout="${archive}"
  if [ ! -f "${layout}/index.json" ]; then
    nix --extra-experimental-features nix-command copy --no-check-sigs --from "${cache}" --to "${private_dir}/store" "${archive}" >&2 || {
      echo "release image ${archive} could not be fetched from ${cache}; nothing was published. A context never compiles a release image: rebuild it from the release tag and push it to the cache." >&2
      return 3
    }
    layout="${private_dir}/store${archive}"
  fi
  source_manifest="$(skopeo --policy "${policy}" inspect --format '{{.Digest}}' "oci:${layout}")" || {
    echo "release image layout ${archive} cannot be read; nothing was published" >&2
    return 3
  }
  [ "${source_manifest}" = "sha256:${expected}" ] || {
    echo "release image layout ${archive} is ${source_manifest}, not the reviewed sha256:${expected}; nothing was published" >&2
    return 3
  }
  tls_args=()
  auth_args=()
  if [ "${NAGARE_MODE:-cloud}" = local ]; then
    tls_args=(--dest-tls-verify=false)
  else
    gcloud auth print-access-token | skopeo login --username oauth2accesstoken \
      --password-stdin --authfile "${private_dir}/auth.json" "${NAGARE_REGISTRY_HOST}" >/dev/null
    auth_args=(--authfile "${private_dir}/auth.json")
  fi
  wire_destination="${destination}"
  if [ "${NAGARE_MODE:-cloud}" = local ] && [ "${NAGARE_REGISTRY_HOST:-}" = k3d-registry.localhost:5000 ] \
      && [ -n "${NAGARE_LOCAL_REGISTRY_FORWARD:-}" ]; then
    [[ "${NAGARE_LOCAL_REGISTRY_FORWARD}" =~ ^127\.0\.0\.1:([0-9]{1,5})$ ]] \
      && [ "${BASH_REMATCH[1]}" -ge 1 ] && [ "${BASH_REMATCH[1]}" -le 65535 ] || {
      echo "local registry forward must be a loopback host and port" >&2
      return 3
    }
    wire_destination="${NAGARE_LOCAL_REGISTRY_FORWARD}/${destination#"${NAGARE_REGISTRY_HOST}/"}"
  fi
  skopeo --policy "${policy}" copy --preserve-digests "${tls_args[@]}" "${auth_args[@]}" \
    "oci:${layout}" "docker://${wire_destination}" >&2
)

publish() {
  case "${kind}" in
    OciImageReferenceArtifact) echo "an OCI reference is read-only" >&2; return 3 ;;
    BuildJobArtifact)
      NAGARE_ARTIFACT_DESTINATION="${destination}" \
      NAGARE_ARTIFACT_EXPECTED_DIGEST="${expected}" \
        bash "${script_dir}/upload-images.sh" --build-only >&2
      ;;
    KubeconfigArtifact) publish_kubeconfig ;;
    LocalRegistryArtifact)
      load_local_substrate
      [ "${destination}" = "$(jq -r .registryHost "${archive}")" ] || {
        echo "local registry destination differs from the reviewed specification" >&2; return 2;
      }
      k3d registry create "$(jq -r .registry "${archive}")" \
        --port "$(jq -r .registryPort "${archive}")" --no-help >&2
      ;;
    LocalClusterArtifact)
      load_local_substrate
      [ "${destination}" = "$(jq -r .cluster "${archive}")" ] || {
        echo "local cluster destination differs from the reviewed specification" >&2; return 2;
      }
      # EP-198: a context with the admin API mounts its own store read-only.
      volume_args=()
      inventory_mount="$(jq -r '.inventoryMount // empty' "${archive}")"
      if [ -n "${inventory_mount}" ]; then
        [[ "${inventory_mount}" == /* && "${inventory_mount}" != *:* && "${inventory_mount}" != *@* ]] || {
          echo "local inventory mount must be an absolute path without ':' or '@'" >&2; return 2;
        }
        [ -d "${inventory_mount}" ] || {
          echo "local inventory mount ${inventory_mount} is not an existing store directory" >&2; return 2;
        }
        volume_args=(--volume "${inventory_mount}:/var/lib/nagare/inventory:ro@server:0")
      fi
      # EP-235: a context with the lifecycle event worker mounts its lifecycle
      # state directory, beside the store, writable.
      lifecycle_mount="$(jq -r '.lifecycleMount // empty' "${archive}")"
      if [ -n "${lifecycle_mount}" ]; then
        [[ "${lifecycle_mount}" == /* && "${lifecycle_mount}" != *:* && "${lifecycle_mount}" != *@* ]] || {
          echo "local lifecycle mount must be an absolute path without ':' or '@'" >&2; return 2;
        }
        [ -d "${lifecycle_mount}" ] || {
          echo "local lifecycle mount ${lifecycle_mount} is not an existing directory" >&2; return 2;
        }
        volume_args+=(--volume "${lifecycle_mount}:/var/lib/nagare/lifecycle@server:0")
      fi
      k3d cluster create "${destination}" \
        --image "$(jq -r .k3sImage "${archive}")" \
        --registry-use "$(jq -r .registryHost "${archive}")" \
        --port "$(jq -r .httpPort "${archive}")" \
        --port "$(jq -r .httpsPort "${archive}")" \
        --k3s-arg "$(jq -r .k3sArg "${archive}")" \
        ${volume_args[@]+"${volume_args[@]}"} \
        --runtime-label "nagare.bootstrap.digest=${expected}@server:0" \
        --kubeconfig-update-default=false --kubeconfig-switch-context=false >&2
      ;;
    GceImageArtifact)
      NAGARE_ARTIFACT_DESTINATION="${destination}" \
      NAGARE_ARTIFACT_EXPECTED_DIGEST="sha256:${expected}" \
        bash "${script_dir}/upload-images.sh" >&2
      ;;
    OciImageArtifact)
      case "${destination}" in
        */attic:*)
          NAGARE_ARTIFACT_DESTINATION="${destination}" \
          NAGARE_ARTIFACT_EXPECTED_DIGEST="sha256:${expected}" \
          NAGARE_ARTIFACT_SOURCE_DIGEST="${source_digest}" \
            bash "${repo_root}/cluster/bootstrap/nix-cache/publish-image.sh" >&2
          ;;
        */net-certmanager-controller:v1.14.0-nagare.1)
          NAGARE_ARTIFACT_DESTINATION="${destination}" \
          NAGARE_ARTIFACT_EXPECTED_DIGEST="sha256:${expected}" \
          NAGARE_ARTIFACT_SOURCE_DIGEST="sha256:${source_digest}" \
            bash "${repo_root}/cluster/bootstrap/net-certmanager/publish-image.sh" >&2
          ;;
        *:sha256-"${expected}") publish_oci_layout ;;
        *) publish_oci_archive ;;
      esac
      ;;
    *) echo "artifact kind ${kind} has no publication transport" >&2; return 2 ;;
  esac
  observe
}

# EP-272: observe every request of a JSON array in one process and print the
# observations as one array in the same order. It is all or nothing: a member's
# failure ends the script with that member's status and prints no array. Each
# member's observe is a plain statement, never inside if, ||, &&, ! or $(...),
# because bash ignores set -e there and a refused guard must stop the script.
observe_batch() {
  batch_dir="$(mktemp -d "${TMPDIR:-/tmp}/nagare-artifact-batch.XXXXXX")"
  chmod 700 "${batch_dir}"
  : >"${batch_dir}/observations"
  local member
  while IFS= read -r member <&3; do
    load_request "${member}"
    batch_resource="$(jq -r '.resource' <<<"${member}")"
    observe >>"${batch_dir}/observations"
  done 3< <(jq -c '.[]' <<<"${batch}")
  batch_resource=""
  jq -sc . "${batch_dir}/observations"
}

case "${action}" in
  observe) observe ;;
  observe-batch) observe_batch ;;
  publish) publish ;;
esac
