# HZR Foundry — in-cluster scratch git (pour charge)

**Date:** 2026-12-30  
**Status:** knobs locked; implement on Talos via Flux.  
**Audience:** a coding agent that can see GitHub (`Segfault198/hzr-platform-mk3` / this house clone `hzr-platform-mk3-git`) and **cannot** see house notes. Everything not in the repos is in this file.

**This pour:** stand up **Forgejo** in namespace `foundry` as the **scratch git host**. One repository per product leaf. ClusterIP only. PVC on Longhorn. Robot accounts for Foreman (admin) and crucible (write). Read-only token for checkers (even if checker Jobs are not in this pour).

**This pour is not:** Foreman, claimer/runner changes, checkers, GitHub PRs, console `/v2`, Ingress/TLS, Forgejo Actions, exposing the UI on the LAN.

Copy this file into `hzr-platform-mk3-git/docs/scratch-git-spec.md` (or the Flux repo’s docs) so the pour can clone it.

---

## 1. Why Forgejo (not GitHub, not a folder, not Gitea Ltd.)

Scratch is the **quarantine pad** for unverified `job_branch` / `tip_sha`. Product origin stays GitHub. Crucibles **must not** `git push` product `origin`.

Options considered:

| Option | Verdict |
|---|---|
| GitHub second org/repo | Extra PAT, extra WAN call, unverified code leaves the plant. Rejected. |
| Longhorn RWX worktree | Shared directory, no SHA pin, two pods on one tree. Rejected. |
| `git-http-backend` + PVC | Tiny, but **no repo-create API**. Foreman would `kubectl exec git init`. Extra provisioner. |
| GitLab | Too heavy (RAM in GB). |
| Gitea | Same shape as Forgejo; governance is a for-profit. |
| **Forgejo** | Single Go binary, ~150–256 MB RAM, HTTP + API to **create a repo per leaf**, SQLite on the PVC is enough. Pick this. |

Image: `codeberg.org/forgejo/forgejo` (pin a **digest** in Flux). Current stable line as of late 2026 is **17.x**; pin the digest at pour time, do not float `latest`.

SQLite on the data PVC. Do not add a Postgres for Forgejo in v1.

Disable or do not use: Actions, packages, mirror-to-GitHub, public signup.

---

## 2. Kubernetes placement

**Cluster:** lab Talos (Mk III), same cluster as `foundry/foundry-foreman` and `foundry/claimer-grok`.

**Namespace:** `foundry` (already exists; PSA **baseline** — see `foundry-foreman/k8s/namespace.yaml`). **ns = Kubernetes namespace.** Do not invent `foundry-scratch`. If Flux does not yet own `foundry`, add the Namespace to mk3 git **or** annotate/label the existing one for Flux adopt — do not create a second `foundry`.

**Flux:** yes. Land manifests (HelmRelease **or** Deployment+PVC+Service) under `hzr-platform-mk3-git` `k8s/apps/foundry-scratch/` and wire it from `k8s/apps/kustomization.yaml`. Prefer HelmRelease of the official Forgejo chart **if** the chart can stay ClusterIP and SQLite; otherwise a small Deployment is fine. Do not `kubectl apply` as the SoT.

**Service:** `ClusterIP` name `forgejo` port **3000**. DNS: `forgejo.foundry.svc.cluster.local` (short: `forgejo.foundry.svc`).

**No Ingress / IngressRoute.** No LAN `scratch.hzr.lab`. Debug with `kubectl -n foundry port-forward svc/forgejo 3000:3000`.

**SSH git:** optional, off in v1. HTTPS only.

**Resources:** request ~256Mi RAM, limit 512Mi (raise only if it OOMs). CPU small.

---

## 3. Disk

StorageClass **`longhorn-lab`** (already `allowVolumeExpansion: true`, 2 replicas).

- PVC **`forgejo-data`**  **2Gi** RWO (not RWX). Mount at Forgejo data dir (`/data`).
- Start 2Gi (lab workers are ~30 GiB disks; 10Gi×2 replicas would starve Longhorn rebuilds). Expand later; do not pick 100Gi “just in case.”
- Scratch git is **source diffs + job branches**, not build artifacts. 2Gi is plenty for house-zero.

---

## 4. Repo shape

**One Forgejo repository per leaf.** Org/user: **`scratch`**.

| Leaf (product identity) | Scratch clone URL (in-cluster) |
|---|---|
| `transport` | `http://forgejo.foundry.svc:3000/scratch/transport.git` |
| `foundry-console` | `http://forgejo.foundry.svc:3000/scratch/foundry-console.git` |
| later leaves | `http://forgejo.foundry.svc:3000/scratch/<leaf-slug>.git` |

**House-zero: create transport and `foundry-console` in this pour** (empty repos). Dynamic create-on-bind is **Foreman later**; document the API call (`POST /api/v1/orgs/scratch/repos` or user repos) so Foreman can copy it.

Do **not** register these as hub leaves. Do not add them to Foreman `LEAVES` as product URLs.

Default branch name: `main` inside Forgejo is fine; **job branches** are `job/…` from the crucible. Product `target_ref` stays GitHub `master` (or the leaf’s real default). Scratch is not a mirror of GitHub history until the crucible pushes (first pour: Job fetches GitHub `target_ref`, works, pushes `job_branch` to scratch — that may be the first objects on scratch).

---

## 5. Who talks to it (git auth)

| Principal | Git access | How |
|---|---|---|
| **Foreman** | Admin: create org/repos, fetch SHA later to open a **GitHub** PR | Forgejo access token (admin or org owner). Stored in a k8s Secret. Not a Transport bearer. |
| **Crucible** (Job) | **Push** (and fetch) `job_branch` on that leaf repo only | Deploy token or per-repo write token in the Job Secret. **Cannot** push GitHub product. |
| **Checker** (later) | **Fetch** only | Read token. Create the account/token **now** so you do not rebuild auth. |
| **Claimer daemon** | **None** | Spawns Jobs; does not git. |
| Humans / console / PA | **None** on ClusterIP | No Ingress. |

v1 may use **one write user `crucible`** with write on all `scratch/*` repos (house-zero). Per-repo tokens are better later. **Do not** give the crucible token Forgejo site-admin.

HTTP basic or `https://<token>@forgejo.foundry.svc:3000/scratch/<leaf>.git`. Put the token in the Job Secret the same way `GIT_TOKEN` works today in `transport` claimer — but this token is **scratch only**.

---

## 6. Network / security

- NetworkPolicy (if the cluster has a default-deny): allow pods in `foundry` and `coding-seat` (crucible Jobs) to **egress TCP 3000** to `forgejo`. Allow Forgejo to DNS. Deny WAN from Forgejo except if the image must pull (it should not at runtime).
- Forgejo `DISABLE_REGISTRATION = true`. Create users/tokens in the pour (Job or documented `curl` once).
- `ROOT_URL` = `http://forgejo.foundry.svc:3000/`.
- No `op://` in the pod. Tokens in Secrets. 1Password may hold a copy of the admin token **item name only in docs** — do not print values.

---

## 7. Success criteria

On Talos, after Flux reconciles:

1. `kubectl -n foundry get svc forgejo` is ClusterIP `:3000`.
2. From a debug pod in `foundry`: `git ls-remote http://<token>@forgejo.foundry.svc:3000/scratch/transport.git` works (empty repo is OK).
3. Push a throwaway branch, fetch it back, delete the branch. PVC still bound.
4. No IngressRoute for Forgejo. `curl` from Tench to `:3000` **fails** unless you port-forward.
5. Flux is the SoT (mk3 git). Image pin is a digest.
6. Tokens for `foreman`, `crucible`, `checker` exist; checker cannot push (prove with a rejected push).

---

## 8. Out of scope

- Changing `claimer_grok.py` / `runner.py` (next pour).
- Estop, Transport `poured` state, Foreman mind.
- GitHub repo factory.
- UI for humans.
- GC/TTL of failed `job_branch`es (later; empty 2Gi is enough).
- Mk II overlay inject.

---

## 9. Open (do not invent)

- Exact Forgejo chart vs raw Deployment — pick one, pin versions, document.
- Whether `foundry` Namespace is already in Flux (today it is kubectl-applied from `foundry-foreman`). **Adopt, do not duplicate.**
- Admin token storage item in 1Password — human creates; pour reads via existing plant Secret pattern if any. Do not invent `op://` paths in git.

---

## 10. House facts (not in git)

- Talos lab, Longhorn SC `longhorn-lab`, Traefik in `traefik` ns.
- Foundry workloads already: `foundry/foundry-foreman`, `foundry/claimer-grok`. Crucibles are Jobs (often `coding-seat` ns — **verify at pour time** and allow that ns to reach Forgejo).
- Tench `172.16.10.168` is **not** the git host.
- Product git stays `github.com/Segfault198/<leaf>`.
- Dual-run house `tench-transport-claimer-grok` stays **off**.
