#!/usr/bin/env bash
# Run with both packaged CLIs on a bootstrapped disposable local context.
# Reuse NAGARE_SMOKE_ROOT on interruption. Never recreate a lost member.
set -euo pipefail
umask 077
CTX="${NAGARE_SMOKE_CONTEXT:?name a local context}"
: "${NAGARECTL:?set the candidate binary}" "${NAGARECTL_PREVIOUS:?set the v0.34.0 binary}"
fail() { echo "broker durability smoke: FAIL: $*" >&2; exit 1; }
[[ $CTX =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid context"
export KUBECONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/nagare/kubeconfigs/$CTX.yaml"
[[ -f $KUBECONFIG ]] || fail "no context kubeconfig"
for binary in "$NAGARECTL_PREVIOUS" "$NAGARECTL"; do
  "$binary" --context "$CTX" context env | grep -Eqx "export NAGARE_MODE='?local'?" || fail "context must be local"
done
previous=$("$NAGARECTL_PREVIOUS" version)
candidate=$("$NAGARECTL" version)
[[ $previous == "nagarectl 0.34.0 (e4dfd86175f318a6da4d66b582205120f1557536)" ]] || fail "expected v0.34.0"
"$NAGARECTL" broker create --help | grep -F -- '--durability development|durable' >/dev/null || fail "candidate lacks durability"
[[ $(kubectl config current-context) == "$CTX" ]] || fail "wrong kubeconfig context"
kubectl config view --minify -o json | jq -e '
  .clusters | length == 1 and (.[0].cluster | (has("proxy-url") | not) and
  (.server | test("^https://(127\\.0\\.0\\.1|0\\.0\\.0\\.0|localhost):[0-9]+$")))' >/dev/null || fail "expected loopback server"
kube() { kubectl --context "$CTX" -n personal "$@"; }
kube get ns personal >/dev/null

# shellcheck source=scripts/lib/drill.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/drill.sh"
drill_init "${NAGARE_SMOKE_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/nagare/broker-durability-smoke/$CTX}/drill"
run=$DRILL_RUN_DIR
reviews=$run/reviews
versions=$(printf '%s\n' "$CTX" "$previous" "$candidate" "$(kube get ns personal -o jsonpath='{.metadata.uid}')")
[[ $(drill_kept versions printf '%s\n' "$versions") == "$versions" ]] || fail "changed context, namespace or binary"
current=$NAGARECTL
N() { "$current" --context "$CTX" "$@"; }
rpk() { kube exec -i "pod/$name-0" -- timeout 30 rpk "$@" -X "brokers=$name.personal.svc.cluster.local:9092"; }
select_broker() {
  name="$1-$DRILL_RUN"
  args=(broker create redpanda "$name" --namespace personal --version v26.1.8
        --size 5Gi --redpanda-smp 1 --redpanda-memory 1G --memory 1536Mi
        --recovery-backup redpanda-backup
        --recovery-key broker-key --recovery-key-version v1)
  full=("${args[@]}" --topic jobs --topic-partitions 1)
  printf '%s\n' "$name-one" "$name-two" "$name-three" "$name-four" > "$run/$name.values"
}
# Never replan an interrupted apply, even if the journal needs manual recovery.
recover_apply() {
  if [[ -e $1.apply.log && ! -f $1.applied ]]; then
    drill_resume_ambiguous "$1.apply.log" || fail "resolve the original transaction in $1.apply.log"
    touch "$1.applied"
  fi
}
create() {
  local dir=$reviews/$1
  shift
  if [[ ! -e $dir.applied && ! -e $dir.apply.log ]]; then
    local found
    found=$(kube get "sts/$name" "pvc/nagare-broker-$name-data" "svc/$name" --ignore-not-found -o name)
    [[ -z $found ]] || fail "occupied address $name"
  fi
  recover_apply "$dir"
  drill_reviewed "$dir" N "${args[@]}" "$@"
  kube rollout status "sts/$name" --timeout=5m
  # Both versions need a running pod to inspect jobs during planning.
  recover_apply "$dir-topic"
  drill_reviewed "$dir-topic" N "${full[@]}" "$@"
}
describe() {
  rpk topic describe jobs -p --format json > "$1.json"
  jq -er 'select(length==1 and .[0].summary.name=="jobs" and .[0].summary.replicas==1) |
    .[0].partitions | select(length==1 and .[0].partition==0) | .[0].high_watermark | numbers' "$1.json"
}
records() {
  local file=$1 count=$2
  : > "$file"
  if ((count)); then
    rpk topic consume jobs -o start -n "$count" --format '%o %v\n' > "$file"
  fi
  awk -v n="$count" 'NR<=n {print NR-1, $0}' "$run/$name.values" | diff -u - "$file" || fail "record mismatch"
}
# An interrupted producer may have landed a prefix. Prove it before sending the suffix.
publish() {
  local file=$1 count=$2 seen
  seen=$(describe "$file.prefix")
  [[ $seen =~ ^[0-4]$ && $seen -le $count ]] || fail "unexpected watermark $seen"
  if ((count == 4 && seen < 3)); then fail "lost records after migration"; fi
  if [[ -e $file.records && $seen != "$count" ]]; then fail "watermark regressed"; fi
  records "$file.prefix" "$seen"
  if ((seen < count)); then
    sed -n "$((seen+1)),${count}p" "$run/$name.values" | rpk topic produce jobs --acks=-1 >> "$file.produce"
  fi
  [[ $(describe "$file") == "$count" ]] || fail "watermark after produce"
  records "$file.records" "$count"
}

# Keep raw evidence as well as the fields used for continuity comparisons.
snapshot() {
  kube get "sts/$name" "pvc/nagare-broker-$name-data" "svc/$name" "pod/$name-0" -o json > "$1.objects"
  jq -e '
    .items | map({key:.kind,value:.}) | from_entries |
    .StatefulSet as $s | .Pod as $p | .PersistentVolumeClaim as $c |
    select($s.status.observedGeneration==$s.metadata.generation and $s.status.readyReplicas==1 and
           $s.status.updatedReplicas==1 and $s.status.currentRevision==$s.status.updateRevision and
           $p.metadata.labels["controller-revision-hash"]==$s.status.currentRevision and
           $p.spec.containers[0].image=="docker.redpanda.com/redpandadata/redpanda:v26.1.8" and
           $p.spec.containers[0].resources.limits.memory=="1536Mi" and
           $p.status.containerStatuses[0].ready==true and $p.status.containerStatuses[0].restartCount==0 and
           $p.status.containerStatuses[0].lastState.terminated==null and
           any($p.spec.volumes[]; .persistentVolumeClaim.claimName==$c.metadata.name)) |
    {stable:[$s.metadata.uid,$c.metadata.uid,$c.spec.volumeName,.Service.metadata.uid],
     revision:$s.status.currentRevision,generation:$s.metadata.generation,
     pod:$p.metadata.uid,rv:$p.metadata.resourceVersion} |
    select(all(.stable[],.revision,.pod,.rv; type=="string" and length>0))' "$1.objects" > "$1.ids" ||
    fail "unready, restarted or incorrectly sized broker in $1.objects"
}

settings() {
  local file=$1 expected=$2 bit=0
  [[ $expected == false ]] || bit=1
  kube exec "$name-0" -- cat /proc/1/cmdline | tr '\000' '\n' > "$file.argv"
  # The pinned rpk execs Redpanda directly. Do not accept an unidentified wrapper.
  [[ $(head -1 "$file.argv") == /opt/redpanda/bin/redpanda ]] || fail "unexpected PID 1"
  for flag in --redpanda-cfg /etc/redpanda/redpanda.yaml --smp=1 --memory=1G --reserve-memory=0M --overprovisioned; do
    grep -Fxq -- "$flag" "$file.argv" || fail "missing $flag"
  done
  if [[ $bit == 0 ]]; then
    if grep -Eq -- 'dev-container|--mode|bypass-fsync|developer.mode' "$file.argv"; then fail "unsafe Redpanda process"; fi
  else
    grep -Fxq -- '--unsafe-bypass-fsync=true' "$file.argv" || fail "missing development baseline"
  fi
  kube exec "$name-0" -- cat /etc/redpanda/redpanda.yaml > "$file.yaml"
  # The yaml writer omits false. The startup log prints the loaded boolean as 0/1.
  kube logs "$name-0" | grep -E 'redpanda\.developer_mode:[01][[:space:]]' > "$file.loaded"
  [[ $(wc -l < "$file.loaded") -eq 1 ]] && grep -Eq "redpanda\\.developer_mode:${bit}[[:space:]]" "$file.loaded" ||
    fail "wrong loaded developer_mode"
  if rpk cluster config get developer_mode > "$file.developer" 2>&1; then
    [[ $(cat "$file.developer") == "$expected" ]] || fail "wrong developer_mode"
  else
    grep -Fq 'Bad Request, Unknown property {developer_mode}' "$file.developer" || fail "developer_mode query failed"
  fi
  kube get --raw "/api/v1/namespaces/personal/pods/$name-0:9644/proxy/v1/node_config" > "$file.node"
  jq -e --argjson expected "$expected" '.developer_mode==$expected' "$file.node" >/dev/null || fail "wrong node mode"
  rpk cluster config get write_caching_default > "$file.cache"
  [[ $(cat "$file.cache") == "\"$expected\"" ]] || fail "wrong cache default"
  rpk topic describe jobs -c > "$file.topic"
  awk -v expected="$expected" '$1=="write.caching" {n++; if ($2!=expected || $3!="DEFAULT_CONFIG") exit 1}
    END {if(n!=1) exit 1}' "$file.topic" || fail "jobs does not inherit write.caching=$expected"
  echo "$name developer_mode=$expected write_caching_default=$expected write.caching=$expected DEFAULT_CONFIG"
}

select_broker fresh
create fresh --durability durable
snapshot "$run/fresh"
[[ $(drill_kept fresh-identity jq -c 'del(.rv)' "$run/fresh.ids") == "$(jq -c 'del(.rv)' "$run/fresh.ids")" ]] ||
  fail "fresh broker replaced"
settings "$run/fresh" false
publish "$run/fresh" 3
snapshot "$run/fresh-final"
cmp "$run/fresh.ids" "$run/fresh-final.ids"

select_broker upgrade
current=$NAGARECTL_PREVIOUS
create before
current=$NAGARECTL
if [[ ! -e $run/baseline ]]; then
  settings "$run/before" true
  publish "$run/before" 3
  snapshot "$run/before"
  drill_saved N "${full[@]}" --save-plan "$reviews/legacy" > "$run/legacy.out"
  jq -e '.operations==[]' "$reviews/legacy/review.json" >/dev/null || fail "legacy replan has operations"
  if N "${full[@]}" --durability durable > "$run/refusal" 2>&1; then fail "unsaved transition accepted"; fi
  grep -Fq 'development -> durable requires --save-plan' "$run/refusal" || fail "unexpected refusal"
  drill_saved N "${full[@]}" --durability durable --save-plan "$reviews/change" > "$run/change.out"
  grep -Fq 'broker durability development -> durable' "$run/change.out" || fail "missing transition"
  jq -e --arg target "standalone:broker-$name/$name/statefulset" '
    .operations | length==1 and (.[0] |
      .operation.action.tag=="UpdateResource" and .operation.executor=="KubernetesExecutor" and
      .operation.resources==[$target] and
      (.summary | contains("durability durable") and contains("write_caching_default=false") and contains("interrupts service")))' \
    "$reviews/change/review.json" >/dev/null || fail "expected only the reviewed StatefulSet update"
  touch "$run/baseline"
fi
# One bounded, uninterrupted watch. On rerun, replay from the original version;
# a compacted version (HTTP 410 or an ERROR event) invalidates this run.
rv=$(jq -er '.rv' "$run/before.ids")
watch=$(mktemp "$run/watch.XXXXXX")
kubectl --context "$CTX" --request-timeout=430s get --raw \
  "/api/v1/namespaces/personal/pods?watch=true&fieldSelector=metadata.name%3D$name-0&resourceVersion=$rv&timeoutSeconds=420" \
  > "$watch" 2> "$watch.err" &
watch_pid=$!
echo "$watch_pid" > "$watch.pid"
stop_watch() { kill "$watch_pid" 2>/dev/null || true; wait "$watch_pid" 2>/dev/null || true; }
trap stop_watch EXIT
sleep 1
kill -0 "$watch_pid" || fail "watch failed, inspect $watch.err and use a fresh run"
recover_apply "$reviews/change"
drill_apply "$reviews/change"
kube rollout status "sts/$name" --timeout=5m
snapshot "$run/after"
jq -se '.[0] as $old | .[1] | .stable==$old.stable and .pod!=$old.pod and
  .revision!=$old.revision and .generation==($old.generation+1)' "$run/before.ids" "$run/after.ids" >/dev/null ||
  fail "controller, volume, claim, Service or rollout changed unexpectedly"
settings "$run/after" false
if [[ ! -e $run/compared ]]; then
  [[ $(describe "$run/migrated") == 3 ]] || fail "watermark changed during migration"
  records "$run/migrated.records" 3
  cmp "$run/before.records" "$run/migrated.records"
  touch "$run/compared"
fi
publish "$run/append" 4
drill_saved N "${full[@]}" --durability durable --save-plan "$reviews/again" > "$run/again.out"
jq -e '.operations==[]' "$reviews/again/review.json" >/dev/null || fail "durable replan has operations"
if N "${full[@]}" --save-plan "$reviews/omitted" > "$run/omitted" 2>&1; then fail "implicit downgrade accepted"; fi
grep -Fq 'requires explicit --durability development' "$run/omitted" || fail "unexpected downgrade refusal"
if N "${full[@]}" --dry-run > "$run/preview" 2>&1; then fail "owned preview accepted"; fi
grep -Fq 'owned by accepted or retained inventory history' "$run/preview" || fail "unexpected preview refusal"
snapshot "$run/repeated"
jq -se '(.[0]|del(.rv))==(.[1]|del(.rv))' "$run/after.ids" "$run/repeated.ids" >/dev/null || fail "replan rolled the broker"

kill -0 "$watch_pid" || fail "watch ended early, preserve evidence and start a fresh run"
stop_watch
trap - EXIT
jq -se --arg pod "$name-0" --slurpfile before "$run/before.ids" --slurpfile after "$run/repeated.ids" '
  $before[0].pod as $old | $after[0].pod as $new |
  select(all(.[]; (.type=="DELETED" or .type=="ADDED" or .type=="MODIFIED") and
    .object.metadata.name==$pod and
    all(.object.status.containerStatuses[]?; .restartCount==0 and .lastState.terminated==null))) |
  select([.[]|select(.type=="DELETED")|.object.metadata.uid]==[$old] and
         [.[]|select(.type=="ADDED")|.object.metadata.uid]==[$new] and
         ([.[].object.metadata.uid]|unique)==([$old,$new]|sort) and
         .[-1].object.metadata.resourceVersion==$after[0].rv) |
  map([.type,.object.metadata.uid,.object.metadata.resourceVersion,.object.status.containerStatuses[0].restartCount])
  ' "$watch" > "$run/pods.json" || fail "watch gap or extra pod/restart, use a fresh run root"
drill_passed
echo "pod replacements=1 container restarts=0
StatefulSet UID unchanged, PVC UID unchanged, volume unchanged, Service UID unchanged
jobs partition 0 high watermark 3 -> 3
offsets 0,1,2 and values identical, appended offset 3
repeat plan writes=0
broker durability smoke: PASS"
