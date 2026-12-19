#!/usr/bin/env bash
set -u
here=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:?output directory}
SERVICES=${SERVICES:-6}
CLIENTS=${CLIENTS:-9}
MESH2=${MESH2:-1}
LEARN_MIN=${LEARN_MIN:-10}
STEADY_MIN=${STEADY_MIN:-45}
POLL_S=${POLL_S:-20}
NS=${AGENT_NS:-honey}
BIND=${BIND:-0}
CHURN_MIN=${CHURN_MIN:-20}
PERIOD=${PERIOD:-15}
CAPACITY=${CAPACITY:-0}
CAP_STEPS=${CAP_STEPS:-15,4,2,1,0.5,0.25,0.1}
STEP_MIN=${STEP_MIN:-8}
RESTART=${RESTART:-0}
STORM=${STORM:-0}
STORM_MIN=${STORM_MIN:-5}
STORM_WORKERS=${STORM_WORKERS:-16}
FLOOD=${FLOOD:-}
FLOOD_MIN=${FLOOD_MIN:-5}
FLOOD_WORKERS=${FLOOD_WORKERS:-8}
FLOOD_PATHS=${FLOOD_PATHS:-50000}
LABEL=sbob/user-defined-profile
CP=runtimeprofiles.profiles.sbob
mkdir -p "$OUT"/{watch,metrics,final,logs}
mark() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) MARK $*" | tee -a "$OUT/marks.log"; }
now() { date -u +%Y-%m-%dT%H:%M:%S.%3NZ; }
pids=()

mesh_namespaces() { cut -f2,4 "$OUT/expected-edges.tsv" | tr '\t' '\n' | sort -u; }
live_pod() { kubectl -n "$1" get pods -l "app=$2" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | awk -v o="${3:-}" '$1 != o && NF == 1 {print $1}' | head -1; }
label_pod() {
  kubectl -n "$1" label pod "$2" "$LABEL=$3" --overwrite > /dev/null 2>> "$OUT/bind/errors.log" || return 1
  local t c
  t=$(now)
  for c in $(kubectl -n "$1" get pod "$2" -o jsonpath='{.spec.containers[*].name}'); do
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$t" "$1" "$2" "$3" "$c" "$4" >> "$OUT/bind.tsv"
  done
}
bind_docs() {
  local ns w c s
  printf 'ns\tworkload\tcontainer\tdocument\tlearned\n' > "$OUT/bind/docs.tsv"
  for ns in $(mesh_namespaces); do
    kubectl -n "$ns" get "$CP" -o json > "$OUT/bind/list-$ns.json" 2>> "$OUT/bind/errors.log"
    for w in $(kubectl -n "$ns" get deploy -o jsonpath='{.items[*].metadata.name}'); do
      for c in $(kubectl -n "$ns" get deploy "$w" -o jsonpath='{.spec.template.spec.containers[*].name}'); do
        s=$(jq -r --arg w "$w" --arg c "$c" '[.items[] | select(.metadata.labels["sbob/workload-name"] == $w and .metadata.labels["sbob/workload-container-name"] == $c and ((.metadata.annotations // {})["sbob/managed-by"] // "") != "User" and ((.metadata.annotations // {})["sbob/report-series-id"] // "") == "" and (.metadata.name | test("-[0-9a-f]{32}$") | not))] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty' "$OUT/bind/list-$ns.json")
        if [ -z "$s" ]; then echo "$ns/$w/$c: no learned profile" >> "$OUT/bind/errors.log"; continue; fi
        kubectl -n "$ns" get "$CP" "$s" -o json | jq --arg n "$w-$c" '{apiVersion, kind, subject, metadata: {name: $n, namespace: .metadata.namespace, labels: {"sbob/subject-type": .metadata.labels["sbob/subject-type"]}, annotations: {"sbob/managed-by": "User"}}, spec}' > "$OUT/bind/doc-$ns-$w-$c.json"
        kubectl create -f "$OUT/bind/doc-$ns-$w-$c.json" >> "$OUT/bind/create.log" 2>&1 || echo "$ns/$w/$c: create failed" >> "$OUT/bind/errors.log"
        printf '%s\t%s\t%s\t%s\t%s\n' "$ns" "$w" "$c" "$w-$c" "$s" >> "$OUT/bind/docs.tsv"
      done
    done
  done
}
bind_all() {
  local ns w p
  for ns in $(mesh_namespaces); do
    for w in $(kubectl -n "$ns" get deploy -o jsonpath='{.items[*].metadata.name}'); do
      for p in $(kubectl -n "$ns" get pods -l "app=$w" -o jsonpath='{.items[*].metadata.name}'); do
        label_pod "$ns" "$p" "$w" bind
      done
    done
  done
}
churn() {
  local rounds r j w ns old new p cid start rest i
  rounds=$(( CHURN_MIN / 5 ))
  [ "$rounds" -ge 1 ] || rounds=1
  printf 't\taction\tns\tworkload\told\tnew\n' > "$OUT/churn.tsv"
  mark churn-start
  for r in $(seq 1 "$rounds"); do
    start=$(date +%s)
    for j in 7 8 9; do
      w=cli-$j; ns=$(cli_ns "$j"); old=$(live_pod "$ns" "$w")
      [ -n "$old" ] || continue
      kubectl -n "$ns" delete pod "$old" --wait=false > /dev/null 2>&1
      new=""
      for i in $(seq 1 60); do
        new=$(live_pod "$ns" "$w" "$old")
        [ -n "$new" ] && break
        sleep 2
      done
      printf '%s\tdelete\t%s\t%s\t%s\t%s\n' "$(now)" "$ns" "$w" "$old" "$new" >> "$OUT/churn.tsv"
      [ -n "$new" ] && label_pod "$ns" "$new" "$w" churn
    done
    if [ "$r" = 2 ]; then
      for j in 7 8 9; do
        w=cli-$j; ns=$(cli_ns "$j"); p=$(live_pod "$ns" "$w")
        [ -n "$p" ] || continue
        cid=$(docker exec kind-control-plane crictl ps -q --name '^cli$' --label "io.kubernetes.pod.name=$p" 2>/dev/null | head -1)
        [ -n "$cid" ] && docker exec kind-control-plane crictl stop "$cid" > /dev/null 2>&1
        printf '%s\trestart\t%s\t%s\t%s\t%s\n' "$(now)" "$ns" "$w" "$p" "$cid" >> "$OUT/churn.tsv"
      done
    fi
    rest=$(( 300 - ($(date +%s) - start) ))
    [ "$rest" -gt 0 ] && sleep "$rest"
  done
  mark churn-end
}

OUT="$OUT/gen" PERIOD="$PERIOD" bash "$here/gen-mesh.sh" "$SERVICES" "$CLIENTS"
manifests=("$OUT/gen/mesh.yaml")
cp "$OUT/gen/expected-edges.tsv" "$OUT/expected-edges.tsv"
if [ "$MESH2" = 1 ]; then
  OUT="$OUT/gen2" PERIOD="$PERIOD" bash "$here/gen-mesh2.sh"
  manifests+=("$OUT/gen2/mesh2.yaml")
  cat "$OUT/gen2/expected-edges.tsv" >> "$OUT/expected-edges.tsv"
fi

resources=$(kubectl api-resources --api-group=profiles.sbob -o name 2>/dev/null | sort -u)
echo "$resources" > "$OUT/resources.txt"

for r in $resources; do
  ( while true; do kubectl get "$r" -A --watch --output-watch-events -o json --request-timeout=0 >> "$OUT/watch/$r.json" 2>> "$OUT/watch/$r.err"; echo "{\"reconnect\":\"$(date -u +%FT%TZ)\"}" >> "$OUT/watch/$r.json"; sleep 2; done ) &
  pids+=($!)
done

if echo "$resources" | grep -q '^runtimeprofiles\.'; then
  ( while true; do kubectl get --raw "/apis/profiles.sbob/v1beta1/runtimeprofiles?watch=true&resourceVersion=fullSpec&timeoutSeconds=3600" 2>> "$OUT/specwatch.err" | while IFS= read -r l; do printf '{"t":%s,"e":%s}\n' "$(date +%s)" "$l"; done >> "$OUT/specwatch.jsonl"; sleep 2; done ) &
  pids+=($!)
fi

poll() {
  while true; do
    t=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    for r in $resources; do
      kubectl get "$r" -A -o json 2>/dev/null | jq -c --arg t "$t" --arg r "$r" '{t:$t, res:$r, items:[.items[] | {ns:.metadata.namespace, kind:.kind, name:.metadata.name, rv:.metadata.resourceVersion, uid:.metadata.uid, created:.metadata.creationTimestamp, labels:(.metadata.labels // {}), ann:((.metadata.annotations // {}) | del(.["kubectl.kubernetes.io/last-applied-configuration"])), status:(.status // null)}]}' >> "$OUT/poll.jsonl"
    done
    sleep "$POLL_S"
  done
}
poll &
pids+=($!)

na_pod=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=bob-daemon -o name 2>/dev/null | head -1)
[ -n "$na_pod" ] || na_pod=$(kubectl -n "$NS" get pods -o name | grep bob-daemon | head -1)
st_pod=$(kubectl -n "$NS" get pods -o name | grep -E '/bob-keeper-' | head -1)
( while true; do
    p=$(kubectl -n "$NS" get pods -l app.kubernetes.io/component=bob-daemon -o name 2>/dev/null | head -1)
    [ -n "$p" ] || p=$(kubectl -n "$NS" get pods -o name | grep bob-daemon | head -1)
    [ -n "$p" ] && kubectl -n "$NS" port-forward "$p" 18080:8080 >> "$OUT/metrics/pf-agent.log" 2>&1
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) port-forward to $p ended" >> "$OUT/metrics/pf-agent.log"
    sleep 2
  done ) &
pids+=($!)
kubectl -n "$NS" port-forward "$st_pod" 18443:8443 > "$OUT/metrics/pf-storage.log" 2>&1 &
pids+=($!)
token=$(kubectl -n "$NS" create token bob-daemon --duration=6h 2>/dev/null || true)
for na in $(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-'); do
  ( while true; do kubectl -n "$NS" logs -f "$na" -c bob-daemon --timestamps --since=5s 2>/dev/null | awk '/Event queue full/ { s = substr($1, 1, 19); e = "unknown"; if (match($0, /"eventType":"[^"]+"/)) e = substr($0, RSTART + 13, RLENGTH - 14); c[s " " e]++; if (s != last) { for (k in c) if (index(k, s) != 1) { print "DROPS " k " " c[k]; delete c[k] } last = s; fflush() } next } { print; fflush() } END { for (k in c) print "DROPS " k " " c[k] }' >> "$OUT/logs/stream-$(basename "$na").agentlog"; sleep 2; done ) &
  pids+=($!)
done

scrape() {
  while true; do
    s=$(date -u +%s)
    curl -s -m 20 http://localhost:18080/metrics | gzip > "$OUT/metrics/agent-$s.prom.gz"
    curl -sk -m 20 https://localhost:18443/metrics | gzip > "$OUT/metrics/storage-$s.prom.gz"
    if [ -n "$token" ] && [ "$(zcat "$OUT/metrics/storage-$s.prom.gz" | grep -c '^storage_')" = 0 ]; then
      curl -sk -m 20 -H "Authorization: Bearer $token" https://localhost:18443/metrics | gzip > "$OUT/metrics/storage-$s.prom.gz"
    fi
    docker exec kind-control-plane crictl stats -o json 2>/dev/null | jq -c --arg t "$s" '{t:($t|tonumber), stats:[.stats[] | {name:.attributes.labels["io.kubernetes.container.name"], pod:.attributes.labels["io.kubernetes.pod.name"], ns:.attributes.labels["io.kubernetes.pod.namespace"], cpu_ns:(.cpu.usageCoreNanoSeconds.value // 0 | tonumber), mem_ws:(.memory.workingSetBytes.value // 0 | tonumber)}]}' >> "$OUT/stats.jsonl"
    for pair in bob-daemon:node-agent bob-keeper:apiserver; do
      c=${pair#*:}
      cid=$(docker exec kind-control-plane crictl ps -q --name "^${pair%%:*}\$" 2>/dev/null | head -1)
      [ -n "$cid" ] || continue
      pid=$(docker exec kind-control-plane crictl inspect -o go-template --template '{{.info.pid}}' "$cid" 2>/dev/null)
      [ -n "$pid" ] || continue
      docker exec kind-control-plane sh -c "echo $s $c fds=\$(ls /proc/$pid/fd | wc -l) threads=\$(ls /proc/$pid/task | wc -l) inotify=\$(ls -l /proc/$pid/fd 2>/dev/null | grep -c inotify) rss_kb=\$(grep VmRSS /proc/$pid/status | tr -s ' ' | cut -d' ' -f2)" >> "$OUT/procs.txt" 2>/dev/null
    done
    sleep 60
  done
}
scrape &
pids+=($!)

INJ_WAIT_S=${INJ_WAIT_S:-720}
NS_A=${NS_A:-mesh-a}
NS_B=${NS_B:-mesh-b}
svc_ns() { if [ $(($1 % 3)) -eq 0 ]; then echo "$NS_B"; else echo "$NS_A"; fi; }
cli_ns() { if [ $(($1 % 4)) -eq 0 ]; then echo "$NS_B"; else echo "$NS_A"; fi; }
pod_of() { kubectl -n "$1" get pods -l "app=$2" --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
ip_of() { kubectl -n "$1" get pod "$2" -o jsonpath='{.status.podIP}' 2>/dev/null; }
row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" "$@" >> "$OUT/injections.tsv"; }
act() { local ns=$1 pod=$2 c=$3; shift 3; echo "$(date -u +%FT%T.%3NZ) $ns/$pod/$c: $*" >> "$OUT/injections.log"; kubectl -n "$ns" exec "$pod" -c "$c" -- sh -c "$*" >> "$OUT/injections.log" 2>&1; }
printf 't\tkind\trule\tns\tpod\tcontainer\tworkload\tsubject\tpeer\n' > "$OUT/injections.tsv"
rate_namespaces() { kubectl get configmap -A --field-selector=metadata.name=mesh-rate -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' 2>/dev/null; }
set_period() {
  local n
  printf '%s\n' "$1" > "$OUT/cap/period"
  for n in $(rate_namespaces); do
    kubectl -n "$n" create configmap mesh-rate --from-file=period="$OUT/cap/period" --dry-run=client -o yaml | kubectl apply -f - > /dev/null
  done
  printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$OUT/cap/periods.tsv"
}
cap_inject() {
  local pod=cap-$1
  kubectl -n mesh-probe run "$pod" --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 100000 > /dev/null 2>&1
  kubectl -n mesh-probe wait --for=condition=Ready "pod/$pod" --timeout=180s > /dev/null 2>&1 || return 0
  sleep 20
  cap_fire "$pod"
}
cap_fire() {
  local pod=$1
  row inject R0001 mesh-probe "$pod" "$pod" "$pod" "exec=/bin/uname" -
  act mesh-probe "$pod" "$pod" 'uname -a > /dev/null'
  row inject R0010 mesh-probe "$pod" "$pod" "$pod" "path=/etc/shadow" -
  act mesh-probe "$pod" "$pod" 'cat /etc/shadow > /dev/null'
  row inject R0002 mesh-probe "$pod" "$pod" "$pod" "path=/etc/group" -
  act mesh-probe "$pod" "$pod" 'cat /etc/group > /dev/null'
  row inject R0006 mesh-probe "$pod" "$pod" "$pod" "path=*serviceaccount*/token" -
  act mesh-probe "$pod" "$pod" 'cat /var/run/secrets/kubernetes.io/serviceaccount/token > /dev/null'
  row inject R0005 mesh-probe "$pod" "$pod" "$pod" "domain=example.com." -
  act mesh-probe "$pod" "$pod" 'nslookup example.com > /dev/null'
  row inject R0011 mesh-probe "$pod" "$pod" "$pod" "net=1.1.1.1:443" -
  act mesh-probe "$pod" "$pod" 'echo | nc -w 2 1.1.1.1 443 > /dev/null'
}
tamper_inject() {
  local pod=tamper-$1
  kubectl -n mesh-probe run "$pod" --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 100000 > /dev/null 2>&1
  kubectl -n mesh-probe wait --for=condition=Ready "pod/$pod" --timeout=180s > /dev/null 2>&1 || return 0
  sleep 20
  row inject R1010 mesh-probe "$pod" "$pod" "$pod" "path=/etc/shadow" -
  act mesh-probe "$pod" "$pod" 'ln -s /etc/shadow /tmp/s'
  row inject R1012 mesh-probe "$pod" "$pod" "$pod" "path=/etc/shadow" -
  act mesh-probe "$pod" "$pod" 'ln /etc/shadow /tmp/h'
}
capacity() {
  local p first=1 na
  mkdir -p "$OUT/cap"
  printf 't\tperiod\n' > "$OUT/cap/periods.tsv"
  for p in $(echo "$CAP_STEPS" | tr ',' ' '); do
    tag=$(echo "$p" | tr . p)
    set_period "$p"
    sleep 120
    if [ "$first" = 1 ]; then mark steady-start; first=0; fi
    mark "cap-$tag-start"
    sleep $(( STEP_MIN * 60 - 240 ))
    mark "cap-$tag-inject"
    cap_inject "$tag"
    sleep 75
    mark "cap-$tag-end"
    for na in $(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-'); do
      kubectl -n "$NS" logs "$na" -c bob-daemon --timestamps --since=$(( STEP_MIN + 1 ))m > "$OUT/logs/cap-$tag-$(basename "$na").agentlog" 2>/dev/null
    done
  done
  mark steady-end
}
restart() {
  local old new ready del d pod
  mkdir -p "$OUT/restart"
  mark steady-start
  mark restart-pre-inject
  cap_inject restart-pre
  sleep 75
  for d in d15 d40 d65; do
    kubectl -n mesh-probe run "cap-restart-$d" --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 100000 > /dev/null 2>&1
  done
  for d in d15 d40 d65; do kubectl -n mesh-probe wait --for=condition=Ready "pod/cap-restart-$d" --timeout=180s > /dev/null 2>&1; done
  sleep 30
  old=$(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-' | head -1)
  kubectl -n "$NS" logs "$old" -c bob-daemon --timestamps > "$OUT/logs/restart-before-$(basename "$old").agentlog" 2>/dev/null
  del=$(date -u +%s)
  mark "restart-delete $(basename "$old")"
  kubectl -n "$NS" delete "$old" --wait=false > /dev/null 2>&1
  for d in 15 40 65; do
    while [ "$(date -u +%s)" -lt $(( del + d )) ]; do sleep 1; done
    mark "restart-inject-d$d"
    cap_fire "cap-restart-d$d"
  done
  new=
  until [ -n "$new" ]; do new=$(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-' | grep -v "^$old\$" | head -1); sleep 1; done
  kubectl -n "$NS" wait --for=condition=Ready "$new" --timeout=600s > /dev/null 2>&1 || kubectl -n "$NS" get pods -o wide >> "$OUT/rollout-problems.txt"
  ready=$(date -u -d "$(kubectl -n "$NS" get "$new" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')" +%s 2>/dev/null)
  [ -n "$ready" ] || ready=$(date -u +%s)
  echo "$(date -u -d "@$ready" +%Y-%m-%dT%H:%M:%SZ) MARK restart-ready $(basename "$new")" | tee -a "$OUT/marks.log"
  for d in 20 60 120; do
    kubectl -n mesh-probe run "cap-restart-$d" --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 100000 > /dev/null 2>&1
  done
  for d in 20 60 120; do
    pod=cap-restart-$d
    kubectl -n mesh-probe wait --for=condition=Ready "pod/$pod" --timeout=180s > /dev/null 2>&1
    while [ "$(date -u +%s)" -lt $(( ready + d )) ]; do sleep 1; done
    mark "restart-inject-$d"
    cap_fire "$pod"
  done
  sleep 180
  mark restart-post-inject
  cap_inject restart-post
  sleep 75
  kubectl -n "$NS" get pods -o wide > "$OUT/restart/agent-pods.txt"
  kubectl -n "$NS" get "$new" -o json > "$OUT/restart/agent-pod.json" 2>/dev/null
  kubectl -n "$NS" logs "$new" -c bob-daemon --timestamps > "$OUT/logs/restart-$(basename "$new").agentlog" 2>/dev/null
  mark steady-end
}
flood() {
  local na bind=flood-deny per loop
  mkdir -p "$OUT/flood"
  case "$FLOOD" in denyall-*) bind=flood-missing ;; esac
  per=$(( FLOOD_PATHS / FLOOD_WORKERS ))
  case "$FLOOD" in
    *-single) loop='while :; do : < /etc/hostname; done' ;;
    *) loop="mkdir -p /d/\$w; n=0; while [ \$n -lt $per ]; do : > /d/\$w/\$n; n=\$((n+1)); done; while :; do n=0; while [ \$n -lt $per ]; do : < /d/\$w/\$n; n=\$((n+1)); done; echo \$w; done" ;;
  esac
  cat > "$OUT/flood/profile.json" <<EOF
{"apiVersion":"profiles.sbob/v1beta1","kind":"RuntimeProfile","metadata":{"name":"flood-deny","namespace":"mesh-probe","labels":{"sbob/subject-type":"container"},"annotations":{"sbob/managed-by":"User"}},"subject":"container","spec":{"matchLabels":{"app":"flood"},"execs":[{"path":"/bin/sh"},{"path":"/bin/busybox"},{"path":"/bin/sleep"}]}}
EOF
  case "$FLOOD" in governed-*) kubectl create -f "$OUT/flood/profile.json" > "$OUT/flood/profile-create.log" 2>&1 ;; esac
  mark steady-start
  mark flood-pre-inject
  tamper_inject flood-pre &
  cap_inject flood-pre
  sleep 75
  mark "flood-start $FLOOD workers=$FLOOD_WORKERS paths=$FLOOD_PATHS bind=$bind"
  kubectl -n mesh-probe apply -f - > /dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: flood, labels: {app: flood, $LABEL: $bind}}
spec:
  restartPolicy: Never
  containers:
  - name: flood
    image: docker.io/library/busybox:1.36
    command: ["sh", "-c", "mkdir -p /d; for w in \$(seq $FLOOD_WORKERS); do ($loop) & done; sleep $(( FLOOD_MIN * 60 ))"]
    resources:
      requests: {cpu: 100m, memory: 64Mi}
      limits: {cpu: "2", memory: 256Mi}
    volumeMounts: [{name: d, mountPath: /d}]
  volumes: [{name: d, emptyDir: {}}]
EOF
  kubectl -n mesh-probe wait --for=condition=Ready pod/flood --timeout=180s > /dev/null 2>&1 || kubectl -n mesh-probe get pod flood -o wide >> "$OUT/rollout-problems.txt"
  sleep 120
  mark flood-inject
  tamper_inject flood-mid &
  cap_inject flood-mid
  sleep $(( FLOOD_MIN * 60 - 120 ))
  mark flood-end
  kubectl -n mesh-probe get pod flood -o json > "$OUT/flood/pod.json" 2>/dev/null
  kubectl -n mesh-probe logs flood --timestamps > "$OUT/flood/rounds.log" 2>/dev/null
  kubectl -n mesh-probe delete pod flood --grace-period=0 --force > /dev/null 2>&1
  kubectl -n "$NS" get pods -o wide > "$OUT/flood/agent-pods.txt"
  for na in $(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-'); do
    kubectl -n "$NS" logs "$na" -c bob-daemon --timestamps --since=$(( FLOOD_MIN + 6 ))m > "$OUT/logs/flood-$(basename "$na").agentlog" 2>/dev/null
    kubectl -n "$NS" logs "$na" -c bob-daemon --timestamps --previous > "$OUT/logs/flood-previous-$(basename "$na").agentlog" 2>/dev/null
  done
  sleep 240
  mark flood-post-inject
  tamper_inject flood-post &
  cap_inject flood-post
  sleep 75
  mark steady-end
}
storm() {
  local na t
  mkdir -p "$OUT/storm"
  printf 't\tlast_pid\n' > "$OUT/storm/lastpid.tsv"
  ( while true; do printf '%s\t%s\n' "$(date -u +%s)" "$(docker exec kind-control-plane cut -d' ' -f5 /proc/loadavg 2>/dev/null)" >> "$OUT/storm/lastpid.tsv"; sleep 10; done ) &
  t=$!
  mark steady-start
  mark storm-pre-inject
  tamper_inject storm-pre &
  cap_inject storm-pre
  sleep 75
  mark storm-start
  kubectl -n mesh-probe apply -f - > /dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: storm, labels: {app: storm}}
spec:
  restartPolicy: Never
  securityContext: {runAsUser: 1000, runAsNonRoot: true}
  containers:
  - name: storm
    image: docker.io/library/busybox:1.36
    command: ["sh", "-c", "for i in \$(seq $STORM_WORKERS); do (while :; do /bin/true; done) & done; sleep $(( STORM_MIN * 60 ))"]
    resources:
      requests: {cpu: 100m, memory: 64Mi}
      limits: {cpu: "2", memory: 256Mi}
EOF
  kubectl -n mesh-probe wait --for=condition=Ready pod/storm --timeout=180s > /dev/null 2>&1 || kubectl -n mesh-probe get pod storm -o wide >> "$OUT/rollout-problems.txt"
  sleep 120
  mark storm-inject
  tamper_inject storm-mid &
  cap_inject storm-mid
  sleep $(( STORM_MIN * 60 - 120 ))
  mark storm-end
  kubectl -n mesh-probe delete pod storm --grace-period=0 --force > /dev/null 2>&1
  kubectl -n "$NS" get pods -o wide > "$OUT/storm/agent-pods.txt"
  for na in $(kubectl -n "$NS" get pods -o name | grep '/bob-daemon-'); do
    kubectl -n "$NS" logs "$na" -c bob-daemon --timestamps --since=$(( STORM_MIN + 6 ))m > "$OUT/logs/storm-$(basename "$na").agentlog" 2>/dev/null
    kubectl -n "$NS" logs "$na" -c bob-daemon --timestamps --previous > "$OUT/logs/storm-previous-$(basename "$na").agentlog" 2>/dev/null
  done
  sleep 240
  mark storm-post-inject
  tamper_inject storm-post &
  cap_inject storm-post
  sleep 75
  kill "$t" 2>/dev/null
  mark steady-end
}
mark apply
for m in "${manifests[@]}"; do kubectl apply -f "$m" > /dev/null; done
for n in $(grep -h -E '^metadata: \{name: [a-z0-9-]+\}$' "${manifests[@]}" | sed -E 's/.*name: ([a-z0-9-]+)\}/\1/' | sort -u); do
  kubectl -n "$n" rollout status deploy --timeout=900s > /dev/null 2>&1 || kubectl -n "$n" get pods -o wide >> "$OUT/rollout-problems.txt"
done
kubectl create namespace mesh-probe > /dev/null 2>&1
kubectl -n mesh-probe run probe --image=docker.io/library/busybox:1.36 --restart=Never --command -- sleep 100000 > /dev/null
kubectl -n mesh-probe wait --for=condition=Ready pod/probe --timeout=300s > /dev/null 2>&1 || kubectl -n mesh-probe get pods -o wide >> "$OUT/rollout-problems.txt"
mark running
kubectl get pods -A -o wide > "$OUT/pods-running.txt"
sleep $(( LEARN_MIN * 60 ))
if [ "$CAPACITY" = 1 ]; then
  capacity
elif [ "$STORM" = 1 ]; then
  storm
elif [ "$RESTART" = 1 ]; then
  restart
elif [ -n "$FLOOD" ]; then
  flood
else
if [ "$BIND" = 1 ]; then
  mkdir -p "$OUT/bind"
  printf 't\tns\tpod\tworkload\tcontainer\tphase\n' > "$OUT/bind.tsv"
  mark bind
  bind_docs
  sleep 5
  bind_all
  sleep 60
  mark bound
fi
mark steady-start
pprof_capture() {
  sleep $(( STEADY_MIN * 60 / 3 ))
  mkdir -p "$OUT/pprof"
  for c in agent:bob-daemon:16060 storage:bob-keeper:16061; do
    comp=${c%%:*}; rest=${c#*:}; sel=${rest%%:*}; port=${rest#*:}
    pod=$(kubectl -n "$NS" get pods -o name | grep -E "/$sel-" | head -1)
    [ -n "$pod" ] || continue
    (
      kubectl -n "$NS" port-forward "$pod" "$port:6060" > "$OUT/pprof/pf-$comp.log" 2>&1 &
      pf=$!
      sleep 5
      for i in 1 2 3; do
        curl -s -m 90 -o "$OUT/pprof/$comp-cpu-$i.pb.gz" "http://localhost:$port/debug/pprof/profile?seconds=60" || rm -f "$OUT/pprof/$comp-cpu-$i.pb.gz"
      done
      curl -s -m 30 -o "$OUT/pprof/$comp-heap.pb.gz" "http://localhost:$port/debug/pprof/heap"
      curl -s -m 30 -o "$OUT/pprof/$comp-goroutine.txt" "http://localhost:$port/debug/pprof/goroutine?debug=1"
      kill $pf 2>/dev/null
    ) &
  done
  wait
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) pprof done" >> "$OUT/marks.log"
}
pprof_capture &
pids+=($!)
sleep $(( STEADY_MIN * 60 ))
mark steady-end

if [ "$BIND" = 1 ]; then
  churn
  sleep 60
fi

ctl=()
for j in 4 5 6; do
  ns=$(cli_ns "$j"); pod=$(pod_of "$ns" "cli-$j")
  [ -n "$pod" ] && ctl+=("$ns/$pod/cli-$j")
done
for c in "${ctl[@]}"; do IFS=/ read -r ns pod w <<< "$c"; act "$ns" "$pod" cli ':'; done
sleep 30
mark control
for c in "${ctl[@]}"; do
  IFS=/ read -r ns pod w <<< "$c"
  peer=$(kubectl -n "$ns" get deploy "$w" -o jsonpath='{.spec.template.spec.containers[0].command[2]}' | grep -o -E 'wget -q -T 2 -O /dev/null http://[^ /]+/' | head -1)
  row control - "$ns" "$pod" cli "$w" "exec=/bin/sleep" -
  act "$ns" "$pod" cli 'sleep 4'
  if [ -n "$peer" ]; then
    hp=${peer##*http://}
    row control - "$ns" "$pod" cli "$w" "peer=${hp%/}" -
    act "$ns" "$pod" cli "$peer > /dev/null 2>&1"
  fi
done
sleep 60
mark inject
for k in 1 2 3; do
  w=cli-$k; ns=$(cli_ns "$k"); pod=$(pod_of "$ns" "$w")
  [ -n "$pod" ] || continue
  cip=$(ip_of "$ns" "$pod")
  row inject R0001 "$ns" "$pod" cli "$w" "exec=/bin/uname" -
  act "$ns" "$pod" cli 'uname -a > /dev/null'
  row inject R0010 "$ns" "$pod" cli "$w" "path=/etc/shadow" -
  act "$ns" "$pod" cli 'cat /etc/shadow > /dev/null'
  row inject R0002 "$ns" "$pod" cli "$w" "path=/etc/group" -
  act "$ns" "$pod" cli 'cat /etc/group > /dev/null'
  row inject R0006 "$ns" "$pod" cli "$w" "path=*serviceaccount*/token" -
  act "$ns" "$pod" cli 'cat /var/run/secrets/kubernetes.io/serviceaccount/token > /dev/null'
  row inject R0005 "$ns" "$pod" cli "$w" "domain=example.com." -
  act "$ns" "$pod" cli 'nslookup example.com > /dev/null'
  row inject R0011 "$ns" "$pod" cli "$w" "net=1.1.1.1:443" -
  act "$ns" "$pod" cli 'echo | nc -w 2 1.1.1.1 443 > /dev/null'
  x=$(awk -F'\t' -v c="$w" -v n="$ns" '$1 ~ /^svc-[0-9]+$/ {all[$1] = 1} $3 == c && $4 == n {t[$1] = 1} END {for (s in all) if (!(s in t)) print s}' "$OUT/expected-edges.tsv" | sort -t- -k2,2n | head -1)
  [ -n "$x" ] || continue
  xi=${x#svc-}; xns=$(svc_ns "$xi"); xport=$((8000 + xi)); xpod=$(pod_of "$xns" "$x"); xip=$(ip_of "$xns" "$xpod")
  [ -n "$xip" ] || continue
  row inject R0011 "$ns" "$pod" cli "$w" "net=$xip:$xport" "$x"
  row inject R0012 "$xns" "$xpod" srv "$x" "net=$cip:$xport" "$w"
  act "$ns" "$pod" cli "echo ping | nc -w 2 $xip $xport > /dev/null"
done
pip=$(ip_of mesh-probe probe)
for i in 1 2 3; do
  s=svc-$i; sns=$(svc_ns "$i"); spod=$(pod_of "$sns" "$s"); sip=$(ip_of "$sns" "$spod"); port=$((8000 + i))
  [ -n "$sip" ] && [ -n "$pip" ] || continue
  row inject R0012 "$sns" "$spod" srv "$s" "net=$pip:$port" probe
  act mesh-probe probe probe "echo ping | nc -w 2 $sip $port > /dev/null"
done
mark inject-end
sleep "$INJ_WAIT_S"
fi
mark end

for r in $resources; do
  kubectl get "$r" -A -o json > "$OUT/final/$r.list.json" 2>/dev/null
done
for ns in $(cut -f2,4 "$OUT/expected-edges.tsv" | tr '\t' '\n' | sort -u); do
  for n in $(kubectl -n "$ns" get runtimeprofiles.profiles.sbob -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    kubectl -n "$ns" get runtimeprofiles.profiles.sbob "$n" -o json > "$OUT/final/rp-$ns-$n.json" 2>/dev/null
  done
done
kubectl get pods -A -o json > "$OUT/final/pods.json"
kubectl get events -A -o json > "$OUT/final/events.json"
for p in $(kubectl -n "$NS" get pods -o name); do
  for c in $(kubectl -n "$NS" get "$p" -o jsonpath='{.spec.containers[*].name}'); do
    kubectl -n "$NS" logs "$p" -c "$c" --timestamps > "$OUT/logs/$(basename "$p")-$c.log" 2>&1
    kubectl -n "$NS" logs "$p" -c "$c" --timestamps --previous > "$OUT/logs/$(basename "$p")-$c.previous.log" 2>/dev/null || rm -f "$OUT/logs/$(basename "$p")-$c.previous.log"
  done
done

for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
pkill -P $$ 2>/dev/null
wait 2>/dev/null
echo "polls: $(wc -l < "$OUT/poll.jsonl") metrics files: $(ls "$OUT/metrics" | wc -l) marks: $(wc -l < "$OUT/marks.log")"
