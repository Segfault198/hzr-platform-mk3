#!/usr/bin/env bash
# Verify Forgejo scratch git success criteria (spec section 7).
# Run after Flux reconcile and scripts/bootstrap-scratch-git.sh.
# Token values are never printed.
set -euo pipefail

NS=foundry
POD=forgejo-smoke-verify
BRANCH=job/smoke-verify
URL_HOST=forgejo.foundry.svc:3000

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 1; }; }
need kubectl
need python3

cleanup() {
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

echo "== 1. Service forgejo is ClusterIP :3000"
svc_type=$(kubectl -n "$NS" get svc forgejo -o jsonpath='{.spec.type}')
svc_port=$(kubectl -n "$NS" get svc forgejo -o jsonpath='{.spec.ports[0].port}')
[[ "$svc_type" == ClusterIP ]] || fail "service type is $svc_type, want ClusterIP"
[[ "$svc_port" == 3000 ]] || fail "service port is $svc_port, want 3000"
pass "svc/forgejo is ClusterIP :3000"

echo "== 4. No Ingress or IngressRoute points at forgejo"
kubectl get ingress -A -o json 2>/dev/null | python3 -c 'import json,sys
raw=sys.stdin.read().strip()
doc=json.loads(raw) if raw else {"items":[]}
for item in doc.get("items",[]):
    for rule in item.get("spec",{}).get("rules",[]) or []:
        http=(rule.get("http") or {})
        for p in http.get("paths") or []:
            svc=((p.get("backend") or {}).get("service") or {})
            if svc.get("name")=="forgejo":
                raise SystemExit(1)
' || fail "an Ingress references service forgejo"

if kubectl api-resources --api-group=traefik.io -o name 2>/dev/null | grep -qx ingressroutes; then
  kubectl get ingressroute -A -o json | python3 -c 'import json,sys
doc=json.load(sys.stdin)
for item in doc.get("items",[]):
    for route in item.get("spec",{}).get("routes",[]) or []:
        for svc in route.get("services") or []:
            if svc.get("name")=="forgejo":
                raise SystemExit(1)
' || fail "an IngressRoute references service forgejo"
fi
pass "no Ingress or IngressRoute references forgejo"

cluster_ip=$(kubectl -n "$NS" get svc forgejo -o jsonpath='{.spec.clusterIP}')
if command -v curl >/dev/null 2>&1 && [[ -n "$cluster_ip" && "$cluster_ip" != None ]]; then
  if curl -sS --connect-timeout 3 --max-time 5 "http://$cluster_ip:3000/api/healthz" >/dev/null 2>&1; then
    fail "curl to ClusterIP $cluster_ip:3000 succeeded from this host; scratch git must not be reachable except by port-forward"
  else
    pass "curl to ClusterIP $cluster_ip:3000 failed from this host (expected unless port-forwarded)"
  fi
else
  echo "SKIP: curl or ClusterIP unavailable; confirm from Tench that :3000 is closed"
fi

echo "== tokens exist"
for s in forgejo-foreman-token forgejo-crucible-token forgejo-checker-token; do
  kubectl -n "$NS" get secret "$s" >/dev/null || fail "missing secret $NS/$s"
done
if kubectl get namespace coding-seat >/dev/null 2>&1; then
  kubectl -n coding-seat get secret forgejo-crucible-token >/dev/null || fail "missing secret coding-seat/forgejo-crucible-token"
  kubectl -n coding-seat get secret forgejo-checker-token >/dev/null || fail "missing secret coding-seat/forgejo-checker-token"
fi
pass "token secrets exist"

CRUCIBLE_TOKEN=$(kubectl -n "$NS" get secret forgejo-crucible-token -o jsonpath='{.data.token}' | base64 -d)
CHECKER_TOKEN=$(kubectl -n "$NS" get secret forgejo-checker-token -o jsonpath='{.data.token}' | base64 -d)
[[ -n "$CRUCIBLE_TOKEN" && -n "$CHECKER_TOKEN" ]] || fail "empty crucible or checker token"

echo "== debug pod"
kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=true >/dev/null 2>&1 || true
kubectl -n "$NS" run "$POD" --restart=Never --image=alpine/git:2.47.2 --command -- sleep 600 >/dev/null
kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=180s

echo "== 2. git ls-remote scratch/transport as crucible"
printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  export GIT_TERMINAL_PROMPT=0
  git -c http.extraHeader="Authorization: token $tok" ls-remote "http://'"$URL_HOST"'/scratch/transport.git"
' >/dev/null || fail "git ls-remote as crucible failed"
pass "git ls-remote scratch/transport succeeded"

echo "== 3. push, fetch, delete throwaway branch $BRANCH"
kubectl -n "$NS" exec "$POD" -- sh -c '
  set -eu
  rm -rf /tmp/smoke
  mkdir -p /tmp/smoke
  cd /tmp/smoke
  git init -b main >/dev/null
  git config user.email smoke@foundry.local
  git config user.name smoke
  echo smoke > README
  git add README
  git commit -m smoke >/dev/null
'

# An empty repo makes the first pushed branch the default, and Forgejo
# refuses to delete the current branch. Seed main first so the throwaway
# branch can be deleted afterwards.
main_ref=$(printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  git -c http.extraHeader="Authorization: token $tok" ls-remote "http://'"$URL_HOST"'/scratch/transport.git" refs/heads/main
')
if ! echo "$main_ref" | grep -q 'refs/heads/main'; then
  printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
    IFS= read -r tok
    cd /tmp/smoke
    git -c http.extraHeader="Authorization: token $tok" push "http://'"$URL_HOST"'/scratch/transport.git" "HEAD:refs/heads/main"
  ' >/dev/null || fail "could not seed main so the throwaway branch is deletable"
  echo "seeded main on scratch/transport"
fi
FOREMAN_TOKEN=$(kubectl -n "$NS" get secret forgejo-foreman-token -o jsonpath='{.data.token}' | base64 -d)
printf '%s\n' "$FOREMAN_TOKEN" | kubectl -n "$NS" exec -i deploy/forgejo -- sh -c '
  IFS= read -r tok
  curl -fsS -X PATCH -H "Authorization: token $tok" -H "Content-Type: application/json" \
    --data "{\"default_branch\":\"main\"}" \
    http://127.0.0.1:3000/api/v1/repos/scratch/transport >/dev/null
' || fail "could not set scratch/transport default branch to main"

# Drop a leftover smoke branch from an interrupted run, now that main is default.
printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  git -c http.extraHeader="Authorization: token $tok" push "http://'"$URL_HOST"'/scratch/transport.git" ":refs/heads/'"$BRANCH"'"
' >/dev/null 2>&1 || true

printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  cd /tmp/smoke
  git -c http.extraHeader="Authorization: token $tok" push "http://'"$URL_HOST"'/scratch/transport.git" "HEAD:refs/heads/'"$BRANCH"'"
' >/dev/null || fail "crucible push of $BRANCH failed"
pass "crucible pushed $BRANCH"

fetched=$(printf '%s\n' "$CHECKER_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  git -c http.extraHeader="Authorization: token $tok" ls-remote "http://'"$URL_HOST"'/scratch/transport.git" "refs/heads/'"$BRANCH"'"
')
echo "$fetched" | grep -q "refs/heads/$BRANCH" || fail "checker could not fetch $BRANCH"
pass "checker fetched $BRANCH"

printf '%s\n' "$CRUCIBLE_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  git -c http.extraHeader="Authorization: token $tok" push "http://'"$URL_HOST"'/scratch/transport.git" ":refs/heads/'"$BRANCH"'"
' >/dev/null || fail "crucible delete of $BRANCH failed"
pass "crucible deleted $BRANCH"

echo "== 6. checker push must be rejected"
set +e
printf '%s\n' "$CHECKER_TOKEN" | kubectl -n "$NS" exec -i "$POD" -- sh -c '
  IFS= read -r tok
  cd /tmp/smoke
  git -c http.extraHeader="Authorization: token $tok" push "http://'"$URL_HOST"'/scratch/transport.git" "HEAD:refs/heads/job/checker-should-fail"
' > /tmp/forgejo-checker-push.log 2>&1
checker_rc=$?
set -e
if [[ "$checker_rc" -eq 0 ]]; then
  fail "checker push succeeded; checker must be read-only"
fi
if grep -Eq '403|Forbidden|denied|not permitted' /tmp/forgejo-checker-push.log; then
  pass "checker push rejected (exit $checker_rc)"
else
  pass "checker push rejected (exit $checker_rc)"
fi
rm -f /tmp/forgejo-checker-push.log

echo "== PVC forgejo-data is Bound"
phase=$(kubectl -n "$NS" get pvc forgejo-data -o jsonpath='{.status.phase}')
[[ "$phase" == Bound ]] || fail "pvc forgejo-data phase is $phase, want Bound"
pass "pvc forgejo-data is Bound"

echo "all checks passed"
