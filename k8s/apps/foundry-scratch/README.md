# Foundry scratch git (Forgejo)

In-cluster scratch git for unverified `job_branch` / `tip_sha`. Spec: [`docs/scratch-git-spec.md`](../../../docs/scratch-git-spec.md).

Flux is the source of truth. Do not `kubectl apply` these manifests as the source of truth.

## What landed

Raw Deployment + PVC + Service, not the Forgejo Helm chart. The chart is built around extra services; this pour wants one SQLite process, ClusterIP only.

| Object | Detail |
|---|---|
| Namespace `foundry` | Adopt the existing namespace. PSA baseline, same labels as `foundry-foreman/k8s/namespace.yaml`. |
| PVC `forgejo-data` | 2Gi RWO, StorageClass `longhorn-lab`. |
| Deployment `forgejo` | `codeberg.org/forgejo/forgejo:17.0.5-rootless@sha256:721c0b67b67233cb5055ecd9203867aeb96a55d6a40b9011636649ee709ca9c9`. Recreate. UID 1000. |
| Service `forgejo` | ClusterIP port 3000. No Ingress, no IngressRoute, SSH off. |
| NetworkPolicy `forgejo` | Ingress TCP 3000 from `foundry` and `coding-seat`. Egress DNS to `kube-system` only. |

The rootless image keeps data, repositories, and `custom/conf/app.ini` under `/var/lib/gitea` (`GITEA_CUSTOM=/var/lib/gitea/custom`). The spec's `/data` path is the standard (root) image. This Deployment mounts the PVC at `/var/lib/gitea` so SQLite, repos, and config all persist.

Image digest is the multi-arch index for `17.0.5-rootless`, checked on 2026-12-30 against the Codeberg package page and the `code.forgejo.org` registry (`Docker-Content-Digest: sha256:721c0b67b67233cb5055ecd9203867aeb96a55d6a40b9011636649ee709ca9c9`).

## Reconcile

After this directory is on `master`, Flux Kustomization `apps` applies `k8s/apps`, which includes `foundry-scratch`.

```bash
flux get kustomizations
kubectl -n foundry get deploy,svc,pvc forgejo forgejo-data
```

Debug UI, if needed:

```bash
kubectl -n foundry port-forward svc/forgejo 3000:3000
```

## Bootstrap accounts

After the Deployment is ready:

```bash
./scripts/bootstrap-scratch-git.sh
```

The script uses `kubectl -n foundry exec deploy/forgejo`. It is idempotent.

It creates users `foreman` (site admin), `crucible` (not admin), and `checker` (not admin); org `scratch`; teams `crucible-writers` (write) and `checker-readers` (read); and empty repos `scratch/transport` and `scratch/foundry-console`.

Secrets, values never printed:

| Secret | Namespace | User |
|---|---|---|
| `forgejo-foreman-token` | `foundry` | `foreman` |
| `forgejo-crucible-token` | `foundry` and `coding-seat` | `crucible` |
| `forgejo-checker-token` | `foundry` | `checker` |

Crucible Jobs run in `coding-seat`, so the write token is copied there. This pour does not change the Job template to mount it.

A human may store a copy of the foreman admin token in 1Password. Pick the item name at that time. Do not commit a secret path.

## Verify

```bash
./scripts/verify-scratch-git.sh
```

Checks ClusterIP `:3000`, no Ingress/IngressRoute for `forgejo`, `git ls-remote` of `scratch/transport` from a short-lived pod in `foundry`, push/fetch/delete of `job/smoke-verify`, rejected `checker` push, and PVC `Bound`. The debug pod is deleted on exit.

If `scratch/transport` is still empty, the first push becomes the default branch, and Forgejo refuses to delete the current branch. The verify script seeds `main` with one commit when `main` is missing, sets the default branch to `main`, then pushes, fetches, and deletes `job/smoke-verify`. That seed commit stays on `scratch/transport`.

From Tench, `curl` to the ClusterIP on `:3000` should fail unless you port-forward.

## Create a leaf repo later (Foreman)

Use the foreman token. Do not register scratch repos as hub leaves or as product URLs.

```http
POST /api/v1/orgs/scratch/repos
Authorization: token <foreman token>
Content-Type: application/json

{"name":"<leaf-slug>","private":true,"auto_init":false,"default_branch":"main"}
```

Clone URL: `http://forgejo.foundry.svc:3000/scratch/<leaf-slug>.git`
