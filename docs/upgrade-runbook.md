# SPDX-FileCopyrightText: Copyright (c) 2026 Red Hat, Inc. All rights reserved.

# =============================================================================
# NICo Upgrade Runbook — step by step
# =============================================================================
# Written during the 2.3.0-pr-760 → 2.4.0-rc.9+46 upgrade (December 2026),
# but applies to any NICo pin move: vendor pin → values → deploy → verify.
#
# Prerequisites: a working deployment of this repo on an OpenShift cluster,
# `oc` logged in, and a branch checked out that carries the target pin.
# =============================================================================

## Overview

An upgrade is three phases, each with its own verification gate:

```
Phase 1 — REPO:    move the vendor submodule to the target pin
Phase 2 — VALUES:  revalidate the render (lint + template) and fix what breaks
Phase 3 — DEPLOY:  the four application releases, close in time, then verify
```

Upgrades are **forward-only**: once the DB migrations run, the previous image
tags are no longer a working rollback. The backups taken before Phase 3 are
the recovery path of last resort (recreate from SQL — expect downtime
proportional to database size).

## Ground rules (learned the hard way)

1. **`git submodule status` on EVERY machine you deploy from.** A clean pin
   in the branch does NOT move the submodule working tree — only
   `git submodule update` does. A stale checkout renders charts from the
   old vendor with values from the new one, and fails in confusing ways.
   Hunt the `+` prefix before building or deploying anything.

2. **Pull from the right remote.** On machines where `origin` is the org
   repo, `git pull` will not reach your fork branch. Use
   `git pull fork <branch>` explicitly.

3. **Every failed `helm upgrade --wait` poisons the live state.** Helm marks
   the release `failed` but leaves the applied objects dirty, and the next
   upgrade's three-way merge does NOT repair fields where the old and new
   stored manifests agree (see "PXE SCC" in the Appendix). If a rollout is
   stuck, fix it BEFORE re-running the deploy — a deployment with
   `ProgressDeadlineExceeded` will make every subsequent `--wait` time out.

4. **Deploy the four releases close in time.** The cloud REST, site-agent
   and Flow form a chain over Temporal; mixed versions fail as silent
   workflow timeouts ("unable to find workflow type: ..."). Minutes apart:
   fine. Overnight: never.

5. **The site-agent step is `make flow-agent`, NOT `deploy-site-agent`.**
   Helm upgrade drops `--set` values that are not re-specified, and only
   flow-agent re-specifies `FLOW_GRPC_ENABLED=true`. Dropping it breaks
   every `/tray` call with `InvokeFlowGRPC` timeouts.

---

## Phase 1 — Repo: move the vendor to the target pin

**Steps**

```bash
# On a NEW branch (never upgrade on the known-good branch):
git checkout deploy/<site> && git checkout -b upgrade/<target-version>

# Point the submodule URL at the fork that carries the pin
# (edit .gitmodules: url = https://github.com/rh-ecosystem-edge/infra-controller)
git submodule sync helm/vendor/infra-controller

# Fetch and checkout the target commit:
cd helm/vendor/infra-controller
git remote add rh https://github.com/rh-ecosystem-edge/infra-controller.git 2>/dev/null || true
git fetch rh <target-commit-sha>
git checkout <target-commit-sha>
cd ../..

# Record the new pointer together with the .gitmodules change:
git add helm/vendor/infra-controller .gitmodules
git commit -m "upgrade: pin infra-controller to <sha> (<version>)"
```

**Verify**

```bash
git submodule status helm/vendor/infra-controller
# EXPECT: <target-sha> with NO prefix (see rule 1). A '+' means the checkout
# diverges from the pin; a '-' means uninitialized. Fix before continuing.
```

If the checkout refuses because of dirty files (old patches applied by the
retired `patch-vendor` mechanism), discard them (`git checkout -- . &&
git clean -fd` inside the submodule) — since 2.4 those fixes are
values-driven (see Phase 2).

---

## Phase 2 — Values: revalidate the render

The values must be adapted to the new vendor before touching the cluster.
Three classes of change to expect: image coordinates, chart API changes,
and image-layout assumptions (paths inside the container).

**Steps**

```bash
make helm-dep-build          # patch-vendor runs here; "skipping" is expected
make helm-lint               # catches renamed/removed chart values
make helm-template > /tmp/render-new.yaml   # full render for inspection
```

Review the render against the previous one. Typical items per class:

1. **Images.** Point every release at the registry that carries the pin
   (Konflux tenant for RH builds):

   ```yaml
   # nico-core.yaml — the chart uses <repository>:<tag> directly:
   global:
     image:
       repository: quay.io/redhat-user-workloads/dsx-ai-factory-tenant/infra-controller-core
       tag: "main"          # MOVING tag — record the digest in a comment:
       # digest: sha256:...

   # nico-rest.yaml — base path; each subchart appends /<image.name>:
   global:
     image: { repository: quay.io/redhat-user-workloads/dsx-ai-factory-tenant, tag: "main" }
   nico-rest-api:        { image: { name: infra-controller-rest-api } }
   nico-rest-workflow:   { image: { name: infra-controller-rest-workflow } }
   nico-rest-db:         { image: { name: infra-controller-rest-db } }
   nico-rest-cert-manager: { image: { name: infra-controller-rest-cert-manager } }
   nico-rest-site-manager: { image: { name: infra-controller-rest-site-manager } }

   # nico-rest-site-agent.yaml — same pattern, plus the top-level override:
   image: { name: infra-controller-rest-site-agent }

   # nico-flow.yaml — the chart composes <repository>:<tag> per component:
   images:
     flow:
       repository: quay.io/redhat-user-workloads/dsx-ai-factory-tenant/infra-controller-flow
       tag: "main"
   ```

   The Konflux tenant registry is readable anonymously; `skopeo inspect
   --format '{{.Digest}}' docker://.../<component>:main` records what you
   validated against.

2. **Chart API changes.** Run `helm template` per release and grep for the
   fields you rely on. Examples from 2.4:
   - The REST migration Job renames to `nico-rest-db-migration-<tag>` and
     its fixes became values: `nico-rest-db.podSecurityContext` (null the
     UID/GID for restricted SCC) and `db.sslMode: require`.
   - Core's `envFrom.databaseCredentials.usernameKey: user` replaces the
     old vendor patch (Crunchy PGO emits key `user`).
   - Hook templates escape kustomize post-renderers — anything fixed in a
     hook template must now be a values knob.

3. **Image-layout assumptions.** Values that reference paths INSIDE the
   container image break when the image source changes (custom Dockerfile
   → Konflux Containerfile). In 2.4: the kea hooks path moved to
   `/usr/lib64/kea/hooks/libdhcp.so` (RHEL layout). Verify any path-bearing
   value against the new image (`podman create` + `podman cp` to extract
   and inspect).

Also retire dead config: subcharts removed from the umbrella leave orphan
values blocks (Flow left the Core umbrella in 2.4 — its values block in
nico-core.yaml rendered into nothing), and kustomize patches targeting
renamed resources (the old migration Job) die silently.

**Verify**

```bash
make helm-lint          # 0 failed across all charts
# Renders include the expected images, and none of the old ones:
helm template nico-rest helm/vendor/infra-controller/helm/rest/nico-rest \
  -n nico-rest -f helm/values/nico-rest.yaml | grep '^\s*image:' | sort -u
# All releases render, and greps for fix-critical fields come back right:
#   migration Job: key: "user", PGSSLMODE: "require", no pinned runAsUser
```

---

## Phase 3 — Deploy: four releases, close in time

**Pre-flight (mandatory)**

```bash
make pre-upgrade          # fails if any pod is unhealthy
make backup-upgrade       # vault unseal keys, VIP baseline, PG dumps of BOTH clusters
make backup-pgbackrest    # optional: physical backup of the site PG cluster
```

Backups land in `backups/upgrade-<timestamp>/`. The vault file contains the
root token — move it offline and delete the local copy. **Do not proceed
without the dumps.**

**Deploy sequence** — cloud first (it owns the workflow definitions and the
site registration), site second, then Flow, then the site-agent that ties
them together. Run each from the same clone, after the Phase 1 verify.

```bash
make deploy-cloud       # REST stack — the migration Job runs as a pre-upgrade hook
make deploy-site        # Core — sqlx migrations run at nico-api startup
make deploy-flow        # Flow — the chart is standalone since 2.4
make flow-agent         # site-agent — see ground rule 5
```

**Per-step verification** — check each before moving to the next:

| Step | Watch | Expect |
|---|---|---|
| deploy-cloud | `oc get jobs -n nico-rest` | the migration Job completes (and self-deletes on success — absence is GOOD) |
| | `oc get pods -n nico-rest` | api, cloud-worker, site-worker, site-manager, cert-manager: new pods Running |
| | `oc logs deploy/nico-rest-api -n nico-rest` | listening; no keycloak 401/`invalid_client` (a secret rotation — see Appendix) |
| deploy-site | `oc get pods -n nico-system` | api, bmc-proxy, dhcp, dns, pxe, ssh-console, hardware-health rolled |
| | migration log | nico-api startup clean |
| deploy-flow | `oc rollout status deployment/flow -n flow` | running; `oc logs` shows the Expected-inventory mirror cycling |
| flow-agent | `oc logs nico-rest-site-agent-0 -n nico-system --since=1h` | "Successfully registered InvokeFlowGRPC workflow and activity" |

**Common failure modes**

- Migration Job fails → helm aborts BEFORE touching deployments: the old
  release stays intact. Diagnose with `oc describe job` + pod logs; the
  usual suspects are the values-driven fixes above.
- ImagePullBackOff → first pull from the tenant registry: check node egress
  and the exact image path in `oc describe pod`.
- CrashLoop with a "no such file or directory" for a config path → the
  chart expects a volume the values do not provide (the 2.4 site-manager
  `credsmgr-ca` mount); check the subchart templates and values defaults.
- Rollout stuck (`FailedCreate`, SCC rejections) → see ground rule 3: fix
  the live object, let the rollout complete, THEN re-run the deploy so the
  release goes green.

**Post-upgrade**

```bash
make post-upgrade       # namespaces + InvokeFlowGRPC + manual-check prompts
```

Then the API-level battery with a fresh token
(`source utils/keycloak_token_gen.sh`):

```bash
curl -sk -H "Authorization: Bearer $TOKEN" \
  "$API_URL/v2/org/ncx/nico/machine?siteId=$SITE1" | jq '. | length'
# machine count unchanged from before the upgrade

curl -sk -H "Authorization: Bearer $TOKEN" \
  "$API_URL/v2/org/ncx/nico/tray?siteId=$SITE1" \
  | jq -r '.[] | "\(.type)\t\(.powerState)"' | sort | uniq -c
# component count and types unchanged; linked components keep their powerState

curl -sk -H "Authorization: Bearer $TOKEN" \
  "$API_URL/v2/org/ncx/nico/tray/validation?siteId=$SITE1" | jq '.totalDiffs'
# 0 — no drift introduced

diff <(oc get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}') \
  backups/upgrade-*/pre-vips.txt && echo "✓ VIPs unchanged"
```

$SITE1 comes from the site identity — never hardcode it:

```bash
export SITE1=$(oc get secret site-registration -n nico-system \
  -o jsonpath='{.data.site-uuid}' | base64 -d)
```

---

## Appendix — incidents from the 2.4 upgrade

**Keycloak client secret rotation (found pre-deploy).** The Makefile used
to generate a fresh `KEYCLOAK_CLIENT_SECRET` per invocation and the chart
writes it unconditionally; every deploy rotated the API↔Keycloak pairing.
Fixed by reading the existing Secret from the cluster (falling back to
random only on first install).

**Site-manager `credsmgr-ca` fatal.** The 2.4 chart mounts the cert-manager
CA bundle from `ca-signing-secret` (key `tls.crt`). Symptom: binary fatal
"read cert manager CA bundle ... no such file or directory". The root cause
that masked it: the first deploy-site ran with a stale submodule (old
charts + new values) whose templates lacked the mount entirely.

**PXE SCC rejection + poisoned live state.** The 2.4 chart defaults
(fsGroup 10001, runAsUser 10001, and a root `fixPermissions` init container
with CHOWN/FOWNER/DAC_OVERRIDE) are all rejected by restricted-v2. The
values fix is documented in the chart itself (`fixPermissions: false`,
null the UID/GID so the SCC assigns them). The extra twist: repeated
`--wait` timeouts left the live deployment with the dirty template while
helm's stored manifests agreed with each other, so no upgrade could repair
it — an `oc patch --type=json` removing the offending fields let the
rollout complete and helm converged on the next deploy.

**Kea hooks path.** `hookLibraryPath` moved to
`/usr/lib64/kea/hooks/libdhcp.so` (RHEL/ISC layout in the Konflux image).
Kea rejects wrong paths at startup with `DHCP4_PARSER_FAIL`.

---

## Checklist (print me)

```
Phase 1  [ ] branch created        [ ] submodule at pin, NO prefix    [ ] committed
Phase 2  [ ] helm-lint 0 failed    [ ] render reviewed                [ ] images correct
Phase 3  [ ] pre-upgrade green     [ ] backup-upgrade done            [ ] deploy-cloud
         [ ] deploy-site           [ ] deploy-flow                    [ ] flow-agent
         [ ] post-upgrade green    [ ] API battery                    [ ] VIPs unchanged
Close    [ ] branch merged after stable days                         [ ] backlog items filed
```
