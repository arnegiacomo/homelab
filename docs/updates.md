# Updates

Renovate, the Mend GitHub app, keeps the pinned versions up to date. Its config is `renovate.json`.

| Update | What happens |
|---|---|
| fugleramme | committed to `main` once CI is green, any time |
| other minors, patches and digests | one weekly commit to `main` once CI is green, branch `renovate/weekly-updates` |
| Renovate, pinned for CI's check of `renovate.json` | its own weekly commit to `main` once CI is green. If CI fails, fix `renovate.json` in the PR and merge it |
| majors | one weekly commit to `main` per dependency once CI is green |
| Gateway API minors and majors | their own weekly PR: the CRDs have to match what Traefik supports |
| k3s minors | their own weekly PR, see [k3s](#k3s) |
| Postgres majors | their own weekly PR: a new major can't start on the old data directory, see [Postgres majors](#postgres-majors) |
| BirdNET-Go on the kitchen Pi | its own weekly PR: it is [deployed by hand](kitchen.md#deploying) |

- Weekly means Renovate picks the update up on Monday between 00:00 and 06:00, Europe/Oslo. The commit lands on `main` on Renovate's first run after CI is green, which can be hours later.
- An update waits until its release is 3 days old. Releases without a timestamp, like those on GHCR, don't wait.
- CI runs `scripts/validate.sh`, which renders every Helm chart with its values, and Renovate's own check of `renovate.json`. It doesn't start anything, so an app that breaks at runtime still gets through.
- There is no PR for an update that is committed to `main`, unless its CI fails. Flux applies the commit within minutes, and the home digest lists it the next morning.
- A failed upgrade fires `FluxResourceNotReady`. See [undoing an update](#undoing-an-update).
- To merge a PR, skim the release notes, check CI and merge. Flux applies it within minutes.

## Pinning

- Images are `repo:tag@sha256:<digest>`, OCI charts have a tag plus a digest, and GitHub Actions are pinned by commit SHA.
- Other versions have a `# renovate:` comment on the line above them.
- Flux checks the cosign signatures of the Flux Operator and External Secrets charts.

## Undoing an update

1. `git revert <commit>` on `main`.
2. In the same commit, add a `packageRules` entry to `renovate.json` with the dependency in `matchPackageNames` and `"allowedVersions": "<bad version"`, or the next weekly update brings it back.
3. Run `scripts/validate.sh` and push. Flux applies the old version within minutes. Remove the rule once a fixed version is out.

Charts that migrate data or CRDs on upgrade (kube-prometheus-stack, Loki) may need fixing forward instead.

## k3s

The system-upgrade-controller upgrades k3s to the version in `infrastructure/config/k3s-upgrade.yaml`, between 00:00 and 06:00. k3s restarts, so DNS and the exit node blip for a moment.

Check the state with `kubectl -n system-upgrade get plans,jobs` and `kubectl get nodes`.

To approve a minor upgrade:

1. Read the k3s and Kubernetes release notes. Check for removed APIs, and that kube-prometheus-stack, Traefik and External Secrets support the new version.
2. Merge the PR. The upgrade runs in the next window.
3. The next morning, check `kubectl get nodes` and `flux get all -A`.

Upgrade one minor at a time.

Rolling back:

- If the upgrade Job fails before k3s restarts, revert the version in `k3s-upgrade.yaml`.
- If k3s runs but something breaks, fix forward.
- If k3s doesn't start, install the old version on the host with `curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION=<old> sh -` and revert the version in git. If that fails, [rebuild](bootstrap.md#rebuilding-from-scratch).

## Postgres majors

Kaneo's Postgres (`apps/kaneo/postgres.yaml`) keeps its data in `<major>/docker` on the PVC `postgres-data`. A new major refuses to start while an older major's directory is there, so the data moves with a dump and restore. Kaneo is down for a few minutes.

1. Check out the PR's branch. Stop Flux from applying `apps`, and stop Kaneo:

   ```sh
   flux --context homelab suspend kustomization apps
   kubectl --context homelab -n kaneo scale deploy/kaneo --replicas 0
   ```

2. Dump the database with the new major's `pg_dump`:

   ```sh
   kubectl --context homelab -n kaneo apply --server-side --field-manager=kustomize-controller -f apps/kaneo/backup.yaml
   kubectl --context homelab -n kaneo create job kaneo-dump-upgrade --from=cronjob/kaneo-dump
   kubectl --context homelab -n kaneo wait job/kaneo-dump-upgrade --for=condition=complete
   ```

3. Delete the old data and start the new major on an empty volume. From here the dump is the only copy:

   ```sh
   kubectl --context homelab -n kaneo scale deploy/postgres --replicas 0
   kubectl --context homelab -n kaneo delete pvc postgres-data
   kubectl --context homelab -n kaneo apply --server-side --field-manager=kustomize-controller -f apps/kaneo/postgres.yaml
   kubectl --context homelab -n kaneo scale deploy/postgres --replicas 1
   kubectl --context homelab -n kaneo rollout status deploy/postgres
   ```

4. Load the dump as in step 2 of [restore Kaneo](backups.md#restore-kaneo). It starts Kaneo again.
5. Merge the PR. Let Flux fetch the merge before resuming, or it first applies the old major again:

   ```sh
   flux --context homelab reconcile source git flux-system
   flux --context homelab resume kustomization apps
   ```

## Elsewhere

- Host packages: [automatic security updates](bootstrap.md#automatic-security-updates).
- Model server: [updates](llm.md#updates).
