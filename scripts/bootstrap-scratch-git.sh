#!/usr/bin/env bash
# Idempotent bootstrap for Forgejo scratch git.
# Run from a workstation with kubectl access after Flux has reconciled
# k8s/apps/foundry-scratch. Talks to Forgejo only via kubectl exec, so the
# ClusterIP service does not need to be exposed.
#
# Creates:
#   users  foreman (site admin), crucible (not admin), checker (not admin)
#   org    scratch
#   teams  crucible-writers (write), checker-readers (read)
#   repos  scratch/transport, scratch/foundry-console (empty)
#   Secrets (token values are never printed):
#     foundry/forgejo-foreman-token
#     foundry/forgejo-crucible-token
#     coding-seat/forgejo-crucible-token   (crucible Jobs run here)
#     foundry/forgejo-checker-token
#     coding-seat/forgejo-checker-token    (checker Jobs run here)
#
# The operator may later copy the foreman admin token into 1Password.
# Choose the item name yourself. This script does not read or write 1Password.
#
# Foreman, later, creates a leaf repo with the foreman token:
#   POST /api/v1/orgs/scratch/repos
#   Authorization: token <foreman token>
#   {"name":"<leaf-slug>","private":true,"auto_init":false,"default_branch":"main"}
set -euo pipefail

NS=foundry
DEPLOY=deploy/forgejo
WORKDIR=$(mktemp -d)
chmod 700 "$WORKDIR"
cleanup() { rm -rf "$WORKDIR"; }
trap cleanup EXIT

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing command: $1" >&2; exit 1; }; }
need kubectl
need python3

fj() {
  kubectl -n "$NS" exec "$DEPLOY" -- "$@"
}

echo "waiting for forgejo deployment"
kubectl -n "$NS" rollout status "$DEPLOY" --timeout=180s

user_exists() {
  local name=$1
  fj forgejo admin user list | awk -v n="$name" 'NR>1 && $2==n { found=1 } END { exit found?0:1 }'
}

ensure_user() {
  local name=$1 admin_flag=$2
  if user_exists "$name"; then
    echo "user $name already exists"
    return 0
  fi
  if [[ "$admin_flag" == admin ]]; then
    fj forgejo admin user create --username "$name" --email "$name@foundry.local" \
      --random-password --admin --must-change-password=false >/dev/null
  else
    fj forgejo admin user create --username "$name" --email "$name@foundry.local" \
      --random-password --must-change-password=false >/dev/null
  fi
  echo "created user $name"
}

ensure_user foreman admin
ensure_user crucible user
ensure_user checker user

fj forgejo admin user list | awk 'NR>1 && ($2=="crucible" || $2=="checker") && $5=="true" { bad=1 } END { exit bad?1:0 }' \
  || { echo "crucible or checker is a site admin; refusing" >&2; exit 1; }

secret_token() {
  local ns=$1 name=$2
  kubectl -n "$ns" get secret "$name" -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true
}

token_ok() {
  # Scoped repository tokens cannot call GET /api/v1/user (needs read:user).
  # Foreman has scope all. Crucible and checker are checked against scratch/transport.
  local user=$1
  if [[ "$user" == foreman ]]; then
    kubectl -n "$NS" exec -i "$DEPLOY" -- sh -c 'IFS= read -r tok; curl -fsS -H "Authorization: token $tok" http://127.0.0.1:3000/api/v1/user'       | python3 -c 'import json,sys; print(json.load(sys.stdin).get("login",""))' 2>/dev/null || true
  else
    kubectl -n "$NS" exec -i "$DEPLOY" -- sh -c 'IFS= read -r tok; curl -sS -o /dev/null -w "%{http_code}" -H "Authorization: token $tok" http://127.0.0.1:3000/api/v1/repos/scratch/transport' || true
  fi
}

write_secret() {
  local ns=$1 name=$2 user=$3 tokenfile=$4
  kubectl -n "$ns" create secret generic "$name" \
    --from-literal=username="$user" \
    --from-file=token="$tokenfile" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "stored secret $ns/$name"
}

ensure_token() {
  local user=$1 scopes=$2 secret=$3
  local existing=""
  existing=$(secret_token "$NS" "$secret")
  if [[ -n "$existing" ]]; then
    local who
    who=$(printf '%s' "$existing" | token_ok "$user")
    if [[ "$user" == foreman && "$who" == foreman ]] || [[ "$user" != foreman && "$who" == 200 ]]; then
      echo "reusing token for $user from $NS/$secret"
      printf '%s' "$existing" > "$WORKDIR/$user.token"
      return 0
    fi
    echo "secret $NS/$secret exists but token does not authenticate as $user; regenerating" >&2
  fi
  local token_name="scratch-$user"
  if ! fj forgejo admin user generate-access-token --username "$user" --token-name "$token_name" --scopes "$scopes" --raw > "$WORKDIR/$user.token" 2>"$WORKDIR/$user.token.err"; then
    echo "could not generate token $token_name for $user." >&2
    echo "If the token name is already used and the Secret is gone, delete that token in Forgejo (port-forward) and rerun." >&2
    exit 1
  fi
  tr -d '\n' < "$WORKDIR/$user.token" > "$WORKDIR/$user.token.tmp"
  mv "$WORKDIR/$user.token.tmp" "$WORKDIR/$user.token"
  chmod 600 "$WORKDIR/$user.token"
  echo "generated token for $user"
}

ensure_token foreman all forgejo-foreman-token
ensure_token crucible write:repository forgejo-crucible-token
ensure_token checker read:repository forgejo-checker-token

api_call() {
  local method=$1 path=$2 data=${3:-}
  if [[ -n "$data" ]]; then
    kubectl -n "$NS" exec -i "$DEPLOY" -- sh -c 'IFS= read -r tok; method=$1; path=$2; data=$3; curl -sS -o /tmp/fj-api.out -w "%{http_code}" -X "$method" -H "Authorization: token $tok" -H "Content-Type: application/json" --data "$data" "http://127.0.0.1:3000$path"; echo; cat /tmp/fj-api.out' sh "$method" "$path" "$data" < "$WORKDIR/foreman.token" > "$WORKDIR/api.raw"
  else
    kubectl -n "$NS" exec -i "$DEPLOY" -- sh -c 'IFS= read -r tok; method=$1; path=$2; curl -sS -o /tmp/fj-api.out -w "%{http_code}" -X "$method" -H "Authorization: token $tok" "http://127.0.0.1:3000$path"; echo; cat /tmp/fj-api.out' sh "$method" "$path" < "$WORKDIR/foreman.token" > "$WORKDIR/api.raw"
  fi
  API_CODE=$(sed -n '1p' "$WORKDIR/api.raw")
  sed '1d' "$WORKDIR/api.raw" > "$WORKDIR/api.body"
}

api_call GET /api/v1/orgs/scratch
if [[ "$API_CODE" == 404 ]]; then
  api_call POST /api/v1/orgs '{"username":"scratch","visibility":"private"}'
  [[ "$API_CODE" == 201 ]] || { echo "create org scratch failed: HTTP $API_CODE" >&2; exit 1; }
  echo "created org scratch"
elif [[ "$API_CODE" == 200 ]]; then
  echo "org scratch already exists"
else
  echo "lookup org scratch failed: HTTP $API_CODE" >&2
  exit 1
fi

team_id() {
  local want=$1
  api_call GET /api/v1/orgs/scratch/teams
  [[ "$API_CODE" == 200 ]] || { echo "list teams failed: HTTP $API_CODE" >&2; exit 1; }
  python3 -c 'import json,sys
want=sys.argv[1]
teams=json.load(open(sys.argv[2]))
for t in teams:
    if t.get("name")==want:
        print(t["id"])
        break
' "$want" "$WORKDIR/api.body"
}

ensure_team() {
  local name=$1 permission=$2 units_json=$3
  local id
  id=$(team_id "$name")
  if [[ -n "$id" ]]; then
    echo "team $name already exists" >&2
    printf '%s' "$id"
    return 0
  fi
  api_call POST /api/v1/orgs/scratch/teams "{\"name\":\"$name\",\"permission\":\"$permission\",\"includes_all_repositories\":true,\"units\":$units_json}"
  [[ "$API_CODE" == 201 ]] || { echo "create team $name failed: HTTP $API_CODE" >&2; exit 1; }
  echo "created team $name" >&2
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$WORKDIR/api.body"
}

WRITERS=$(ensure_team crucible-writers write '["repo.code"]')
READERS=$(ensure_team checker-readers read '["repo.code"]')

api_call PUT "/api/v1/teams/$WRITERS/members/crucible"
[[ "$API_CODE" == 204 || "$API_CODE" == 200 ]] || { echo "add crucible to writers failed: HTTP $API_CODE" >&2; exit 1; }
api_call PUT "/api/v1/teams/$READERS/members/checker"
[[ "$API_CODE" == 204 || "$API_CODE" == 200 ]] || { echo "add checker to readers failed: HTTP $API_CODE" >&2; exit 1; }
echo "team membership ensured"

ensure_repo() {
  local name=$1
  api_call GET "/api/v1/repos/scratch/$name"
  if [[ "$API_CODE" == 200 ]]; then
    echo "repo scratch/$name already exists"
    return 0
  fi
  if [[ "$API_CODE" != 404 ]]; then
    echo "lookup scratch/$name failed: HTTP $API_CODE" >&2
    exit 1
  fi
  # Foreman can repeat this call later for a new leaf:
  # POST /api/v1/orgs/scratch/repos
  api_call POST /api/v1/orgs/scratch/repos "{\"name\":\"$name\",\"private\":true,\"auto_init\":false,\"default_branch\":\"main\"}"
  [[ "$API_CODE" == 201 ]] || { echo "create scratch/$name failed: HTTP $API_CODE" >&2; exit 1; }
  echo "created empty repo scratch/$name"
}

ensure_repo transport
ensure_repo foundry-console

write_secret "$NS" forgejo-foreman-token foreman "$WORKDIR/foreman.token"
write_secret "$NS" forgejo-crucible-token crucible "$WORKDIR/crucible.token"
write_secret "$NS" forgejo-checker-token checker "$WORKDIR/checker.token"

if kubectl get namespace coding-seat >/dev/null 2>&1; then
  write_secret coding-seat forgejo-crucible-token crucible "$WORKDIR/crucible.token"
  write_secret coding-seat forgejo-checker-token checker "$WORKDIR/checker.token"
else
  echo "namespace coding-seat not found; crucible and checker tokens stored only in $NS" >&2
fi

echo "bootstrap complete"
