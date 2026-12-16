# SPDX-FileCopyrightText: Copyright (c) 2026 Red Hat, Inc. All rights reserved.
# SPDX-License-Identifier: Apache-2.0

.PHONY: check-prereqs bootstrap-cluster bootstrap-clean patch-vendor
.PHONY: docker-build-ubi docker-push-ubi docker-build-core docker-push-core docker-build-nicocli docker-push-nicocli helm-dep-build helm-lint helm-template
.PHONY: build-machine-a-tron bootstrap-machine-a-tron machine-a-tron-status
.PHONY: deploy-prereqs deploy-cloud-infra deploy-cloud
.PHONY: deploy-site-infra vault-init vault-admin-cert ensure-ssh-host-key deploy-site deploy-site-agent deploy-flow flow-agent
.PHONY: deploy-all-cloud patch-keycloak-route bootstrap-org deploy-all-site status undeploy
.PHONY: pre-upgrade backup-upgrade backup-pgbackrest upgrade-apps post-upgrade
.PHONY: reset-dpu-endpoint

# Upstream source repo (git submodule, read-only)
UPSTREAM ?= helm/vendor/infra-controller

# Upstream chart paths
NICO_REST_CHART := $(UPSTREAM)/helm/rest/nico-rest
NICO_CORE_CHART := $(UPSTREAM)/helm
NICO_FLOW_CHART := $(UPSTREAM)/helm/nico-flow
NICO_SITE_AGENT_CHART := $(UPSTREAM)/helm/rest/nico-rest-site-agent
NICO_TEMPORAL_CHART := $(UPSTREAM)/rest-api/temporal-helm/temporal

# Image configuration
IMAGE_REGISTRY ?= quay.io/fdupont-redhat
IMAGE_TAG ?= latest
DOCKERFILE_DIR := docker/ubi

# Namespace the machine-a-tron BuildConfig/ImageStream/Deployment live in.
MAT_NAMESPACE ?= nico-system

# machine-a-tron TEST overlay. Layers the RBAC/host-discovery bypass flags and
# emulator networks onto the site profile — TEST/DEV ONLY, never a real site.
# Opt in with `make deploy-site MAT=1` (see machine-a-tron-testing-guide.md).
# Off by default so `make deploy-site` cannot ship the bypass flags.
MAT_VALUES := helm/values/nico-core-mat.yaml
MAT ?=

# Site-config values layered onto nico-core.yaml. The base disables siteConfig
# (no pools) so `make deploy-site` never silently ships RBAC bypasses; Core
# exits without resource pools, so a real deploy MUST supply them. Default is
# the production overlay (pools/networks, no bypass); MAT=1 swaps to the
# machine-a-tron overlay, which carries its own pools + emulator bypass flags.
# Override with SITE_VALUES=<file> for a site-specific config.
SITE_VALUES ?= helm/values/nico-core-site.yaml
SITE_CONFIG_FLAG := $(if $(MAT),-f $(MAT_VALUES),-f $(SITE_VALUES))

# Vault topology auto-selection. HA (3-node Raft) needs >=3 schedulable nodes;
# a single-node (SNO/VM) or 2-node cluster falls back to standalone Vault (file
# storage) so the default `make deploy-all-site` works everywhere without a
# separate -crc variant. "Schedulable" excludes nodes with a NoSchedule/
# NoExecute taint (control-plane, infra, etc.) — the vault chart's default
# hard pod anti-affinity needs one *untainted* node per replica, and counting
# tainted nodes here causes `deploy-site-infra` to pick ha on clusters that
# don't actually have 3 nodes free to run it (FailedScheduling: pod anti-
# affinity + untolerated taints). Detection runs `oc get nodes -o json` + jq;
# if oc/jq are unreachable (empty result) it defaults to standalone, which
# deploys anywhere. Force explicitly with VAULT_MODE=ha or VAULT_MODE=standalone.
NODE_COUNT := $(shell oc get nodes -o json 2>/dev/null | jq '[.items[] | select((.spec.unschedulable != true) and (([.spec.taints[]? | select(.effect=="NoSchedule" or .effect=="NoExecute")] | length) == 0))] | length' 2>/dev/null)
VAULT_MODE ?= $(if $(filter-out 0 1 2,$(NODE_COUNT)),ha,standalone)
# CRC_VAULT_OVERRIDES is defined further down; use recursive '=' so it resolves
# at recipe time regardless of definition order.
VAULT_OVERRIDES = $(if $(filter standalone,$(VAULT_MODE)),$(CRC_VAULT_OVERRIDES),)

# Cluster ingress domain (auto-detected from OpenShift)
CLUSTER_DOMAIN ?= $(shell oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null)

# Kustomize post-renderer for upstream chart patches
POST_RENDERER_DIR := $(CURDIR)/helm/plugins/kustomize-post-renderer
POST_RENDERER := kustomize-post-renderer
export PATH := $(POST_RENDERER_DIR):$(PATH)
CLOUD_KUSTOMIZE := $(CURDIR)/helm/kustomize/nico-rest
INFRA_CLOUD_KUSTOMIZE := $(CURDIR)/helm/kustomize/infra-cloud
SITE_KUSTOMIZE := $(CURDIR)/helm/kustomize/nico-core

# =============================================================================
# Secrets Management
# =============================================================================

# Generate Keycloak client secret once per make session
# Same secret used across all targets in a single make invocation
# Read the existing keycloak-client-secret from the cluster so upgrades do
# NOT rotate it (the chart template writes the value unconditionally, and
# rotating it breaks the nico-rest-api ↔ Keycloak ncx-service client-credentials
# pairing). Fall back to a fresh random value only on first install, when the
# Secret does not exist yet. Keycloak holds the canonical ncx-service secret;
# if the two ever diverge, seed this from the Keycloak admin API before deploying.
KEYCLOAK_CLIENT_SECRET := $(shell oc get secret keycloak-client-secret -n nico-rest \
	-o jsonpath='{.data.keycloak-client-secret}' 2>/dev/null | base64 -d)
ifeq ($(strip $(KEYCLOAK_CLIENT_SECRET)),)
KEYCLOAK_CLIENT_SECRET := $(shell openssl rand -base64 32)
endif

# =============================================================================
# Prerequisites
# =============================================================================

# Verifies local tools this Makefile shells out to, including the pyyaml
# module kustomize-post-renderer needs (missing it fails post-render with
# an error Helm swallows).
check-prereqs:
	@echo "=== Checking required tools ===" && \
	MISSING=0; \
	for bin in oc helm kustomize podman python3 git curl jq ssh-keygen; do \
		if command -v $$bin >/dev/null 2>&1; then \
			echo "  [OK]      $$bin ($$(command -v $$bin))"; \
		else \
			echo "  [MISSING] $$bin"; \
			MISSING=1; \
		fi; \
	done; \
	if python3 -c "import yaml" >/dev/null 2>&1; then \
		echo "  [OK]      python3 module: yaml (pyyaml)"; \
	else \
		echo "  [MISSING] python3 module: yaml (pyyaml)"; \
		echo "            install with: pip3 install --user --break-system-packages pyyaml"; \
		MISSING=1; \
	fi; \
	if oc whoami >/dev/null 2>&1; then \
		echo "  [OK]      oc is logged in to $$(oc whoami --show-server 2>/dev/null)"; \
		SC=$$(oc get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{end}' 2>/dev/null); \
		if [ -n "$$SC" ]; then \
			echo "  [OK]      default StorageClass: $$SC"; \
		else \
			echo "  [MISSING] no default StorageClass — PG, Vault, NATS, and Temporal PVCs will fail"; \
			MISSING=1; \
		fi; \
	else \
		echo "  [MISSING] oc is not logged in to a cluster"; \
		echo "            (skipping default StorageClass check)"; \
		MISSING=1; \
	fi; \
	echo "" && \
	if [ $$MISSING -eq 1 ]; then \
		echo "One or more prerequisites are missing. See README.md Prerequisites section." && \
		exit 1; \
	else \
		echo "All prerequisites satisfied."; \
	fi

# =============================================================================
# Cluster Bootstrap (optional) — create the OpenShift cluster NICo deploys onto
# =============================================================================
# NICo itself is entirely day-2. This target is for fresh test beds: it
# installs a single-node OpenShift (SNO) on a local libvirt VM (static IP)
# via the Assisted Installer, plus LVM Storage so a default StorageClass
# exists. Self-contained in cluster/bootstrap.sh — a trimmed SNO-only
# extraction of the rh-ecosystem-edge/openshift-dpf cluster chain; nothing
# DPU/DPF-related runs. Idempotent: an already-installed cluster just
# (re)downloads its kubeconfig.
#
# Required: NICO_BASE_DOMAIN, NICO_API_IP (node IP; DNS for
# api.<name>.<domain> and *.apps.<name>.<domain> must resolve to it),
# NICO_GW, NICO_DNS. All other NICO_* vars (name, version, pull secret,
# netmask, VM sizing, bridge) have defaults in cluster/bootstrap.sh —
# empty values passed here fall through to those defaults.
# Host prerequisites: authenticated aicli, libvirt (virt-install), and a
# bridge (default mgmt-br) on the network that hosts NICO_API_IP.

bootstrap-cluster:
	@bash cluster/bootstrap.sh install \
		NICO_CLUSTER_NAME='$(NICO_CLUSTER_NAME)' \
		NICO_BASE_DOMAIN='$(NICO_BASE_DOMAIN)' \
		NICO_API_IP='$(NICO_API_IP)' \
		NICO_GW='$(NICO_GW)' \
		NICO_DNS='$(NICO_DNS)' \
		NICO_NETMASK='$(NICO_NETMASK)' \
		NICO_OPENSHIFT_VERSION='$(NICO_OPENSHIFT_VERSION)' \
		NICO_PULL_SECRET='$(NICO_PULL_SECRET)' \
		NICO_VM_PREFIX='$(NICO_VM_PREFIX)'

bootstrap-clean:
	@bash cluster/bootstrap.sh clean \
		NICO_CLUSTER_NAME='$(NICO_CLUSTER_NAME)' \
		NICO_VM_PREFIX='$(NICO_VM_PREFIX)' \
		NICO_DISK_PATH='$(NICO_DISK_PATH)'

# =============================================================================
# Container Images
# =============================================================================

docker-build-ubi:
	@for img in nico-rest-api nico-rest-workflow nico-rest-site-manager nico-rest-site-agent \
		nico-rest-db nico-rest-cert-manager nico-flow nico-psm nico-nsm; do \
		echo "Building $$img..." && \
		podman build -t $(IMAGE_REGISTRY)/$$img:$(IMAGE_TAG) \
			-f $(DOCKERFILE_DIR)/Dockerfile.$$img $(UPSTREAM)/rest-api; \
	done

docker-build-nicocli:
	podman build --platform linux/amd64 \
		-t $(IMAGE_REGISTRY)/nicocli:$(IMAGE_TAG) \
		-f $(DOCKERFILE_DIR)/Dockerfile.nicocli $(UPSTREAM)/rest-api

docker-push-nicocli:
	podman push $(IMAGE_REGISTRY)/nicocli:$(IMAGE_TAG)

# nico-core/nico-admin-cli build on UBI and need a live RHEL subscription to
# `dnf install rust-toolset` mid-build (see Dockerfile.nico-core) — unlike the
# plain-Debian machine-a-tron image, there's no way around this. Provide your
# own RHSM org ID / activation key as plain files (never as --build-arg, which
# would bake them into image history); the Dockerfile mounts them as ephemeral
# BuildKit secrets that never touch a layer.
RHSM_ORG_FILE ?= /tmp/rhsm_org
RHSM_ACTIVATIONKEY_FILE ?= /tmp/rhsm_activationkey

docker-build-core:
	podman build \
		--secret id=rhsm_org,src=$(RHSM_ORG_FILE) \
		--secret id=rhsm_activationkey,src=$(RHSM_ACTIVATIONKEY_FILE) \
		-t $(IMAGE_REGISTRY)/nico-core:$(IMAGE_TAG) \
		-f $(DOCKERFILE_DIR)/Dockerfile.nico-core $(UPSTREAM)
	podman build \
		--secret id=rhsm_org,src=$(RHSM_ORG_FILE) \
		--secret id=rhsm_activationkey,src=$(RHSM_ACTIVATIONKEY_FILE) \
		-t $(IMAGE_REGISTRY)/nico-admin-cli:$(IMAGE_TAG) \
		-f $(DOCKERFILE_DIR)/Dockerfile.nico-admin-cli $(UPSTREAM)

docker-push-core:
	podman push $(IMAGE_REGISTRY)/nico-core:$(IMAGE_TAG)
	podman push $(IMAGE_REGISTRY)/nico-admin-cli:$(IMAGE_TAG)

docker-push-ubi:
	@for img in nico-rest-api nico-rest-workflow nico-rest-site-manager nico-rest-site-agent \
		nico-rest-db nico-rest-cert-manager nico-flow nico-psm nico-nsm; do \
		echo "Pushing $$img..." && \
		podman push $(IMAGE_REGISTRY)/$$img:$(IMAGE_TAG); \
	done

# machine-a-tron is dev/test tooling only, built as an amd64 Linux binary.
# Cross-arch podman/qemu emulation on Apple Silicon is unreliable for Rust
# builds, so this builds in-cluster via an OpenShift Build on a real amd64
# node and pushes straight to the internal registry (no external registry
# needed). The Dockerfile is copied into the submodule only for the duration
# of the upload, since oc's binary Docker strategy requires it inside the
# build context.
build-machine-a-tron:
	oc get bc machine-a-tron -n $(MAT_NAMESPACE) >/dev/null 2>&1 || \
		oc new-build --binary --strategy=docker --name=machine-a-tron -n $(MAT_NAMESPACE)
	cp docker/testing/Dockerfile.machine-a-tron $(UPSTREAM)/Dockerfile
	oc start-build machine-a-tron -n $(MAT_NAMESPACE) --from-dir=$(UPSTREAM) --wait; \
		rc=$$?; rm -f $(UPSTREAM)/Dockerfile; exit $$rc

# `nico-admin-cli` bundled in the nico-api pod, using its own mounted mTLS
# client certs. Its default target (carbide-api.forge-system) doesn't exist
# here, so the connection flags are mandatory. See machine-a-tron-testing-guide.md.
# NOTE: --api-url replaced --carbide-api upstream (v2.2.0-pr); --carbide-api
# is gone entirely (--carbide-url is the closest surviving alias).
NICO_ADMIN_CLI := oc exec -n $(MAT_NAMESPACE) deploy/nico-api -- /opt/nico/nico-admin-cli \
	--api-url https://nico-api.$(MAT_NAMESPACE).svc.cluster.local:1079 \
	--client-cert-path /run/secrets/spiffe.io/tls.crt \
	--client-key-path /run/secrets/spiffe.io/tls.key \
	--forge-root-ca-path /run/secrets/spiffe.io/ca.crt

# Bootstraps the BMC/UEFI credentials machine-a-tron's bmc-mock validates
# against (crates/bmc-mock/src/lib.rs). Idempotent: safe to re-run, existing
# credentials just fail with "already exists" (ignored).
bootstrap-machine-a-tron:
	oc rollout status deployment/nico-api -n $(MAT_NAMESPACE) --timeout=5m
	$(NICO_ADMIN_CLI) credential add-bmc --kind=site-wide-root --username root --password 'SiteR00t-P@ssw0rd' || true
	$(NICO_ADMIN_CLI) credential add-host-factory-default --vendor dell --username root --password factory_password || true
	$(NICO_ADMIN_CLI) credential add-dpu-factory-default --username root --password 0penBmc || true
	$(NICO_ADMIN_CLI) credential add-uefi --kind=dpu --password=mock-uefi-password || true
	$(NICO_ADMIN_CLI) credential add-uefi --kind=host --password=mock-uefi-password || true

# Managed hosts + state, straight from Core gRPC. Empty rows are normal
# until machine-a-tron's DHCP/discovery cycle catches up (a few minutes).
machine-a-tron-status:
	$(NICO_ADMIN_CLI) managed-host show

# =============================================================================
# Helm Charts
# =============================================================================

# Patches for the read-only upstream submodule. Kustomize post-renderers are
# not applied to helm hook resources, so OpenShift-breaking bits in
# pre-install hook templates are fixed with a git patch instead. See
# patches/vendor/README.md. Idempotent: skips if already applied, fails
# loudly if the submodule commit moved so the patch no longer applies.
VENDOR_PATCH := patches/vendor/infra-controller.patch

patch-vendor:
	git submodule update --init
ifneq ($(wildcard $(VENDOR_PATCH)),)
	@cd $(UPSTREAM) && \
	if git apply --reverse --check $(CURDIR)/$(VENDOR_PATCH) >/dev/null 2>&1; then \
		echo "Vendor patch already applied"; \
	elif git apply --check $(CURDIR)/$(VENDOR_PATCH) >/dev/null 2>&1; then \
		git apply $(CURDIR)/$(VENDOR_PATCH) && echo "Vendor patch applied"; \
	else \
		echo "ERROR: $(VENDOR_PATCH) does not apply to the checked-out $(UPSTREAM) commit." >&2; \
		echo "The submodule may have moved — rebase the patch or update the pin." >&2; \
		exit 1; \
	fi
else
	@echo "No vendor patch present — skipping ($(VENDOR_PATCH))"
endif

helm-dep-build:
	git submodule update --init
	$(MAKE) patch-vendor
	helm repo add temporal https://go.temporal.io/helm-charts --force-update
	helm repo add hashicorp https://helm.releases.hashicorp.com --force-update
	helm repo add nats https://nats-io.github.io/k8s/helm/charts/ --force-update
	helm repo update >/dev/null
	helm dependency build helm/infra-cloud/
	helm dependency build helm/infra-site/

helm-lint: helm-dep-build
	helm lint helm/nvidia-infra-controller-prereqs/
	helm lint helm/infra-cloud/
	helm lint helm/infra-site/
	helm template nico-rest $(NICO_REST_CHART) -n nico-rest -f helm/values/nico-rest.yaml > /dev/null
	helm template nico-core $(NICO_CORE_CHART) -n nico-system -f helm/values/nico-core.yaml > /dev/null
	helm template nico-core $(NICO_CORE_CHART) -n nico-system -f helm/values/nico-core.yaml -f $(MAT_VALUES) > /dev/null

helm-template: helm-dep-build
	@echo "--- prereqs ---"
	helm template prereqs helm/nvidia-infra-controller-prereqs/
	@echo "--- infra-cloud ---"
	helm template infra-cloud helm/infra-cloud/ -n nico-rest \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(INFRA_CLOUD_KUSTOMIZE)
	@echo "--- temporal ---"
	helm template temporal $(NICO_TEMPORAL_CHART) -n nico-rest \
		-f helm/values/temporal.yaml 2>/dev/null || \
		echo "(temporal chart not available locally — add repo with: helm repo add temporal https://go.temporal.io/helm-charts)"
	@echo "--- nico-rest (upstream) ---"
	helm template nico-rest $(NICO_REST_CHART) -n nico-rest \
		-f helm/values/nico-rest.yaml \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(CLOUD_KUSTOMIZE)
	@echo "--- infra-site ---"
	helm template infra-site helm/infra-site/ -n nico-system
	@echo "--- nico-core (upstream) ---"
	helm template nico-core $(NICO_CORE_CHART) -n nico-system \
		-f helm/values/nico-core.yaml $(SITE_CONFIG_FLAG) \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(SITE_KUSTOMIZE)
	@echo "--- nico-rest-site-agent (upstream) ---"
	helm template site-agent $(NICO_SITE_AGENT_CHART) -n nico-system \
		-f helm/values/nico-rest-site-agent.yaml

# =============================================================================
# Deploy — Cloud Profile
# =============================================================================

deploy-prereqs:
	helm upgrade --install -n default nvidia-infra-controller-prereqs \
		helm/nvidia-infra-controller-prereqs/ \
		--wait --timeout 15m

deploy-cloud-infra: helm-dep-build
	helm upgrade --install -n nico-rest nico-rest-infra \
		helm/infra-cloud/ \
		--create-namespace --wait --timeout 10m \
		--set nico-rest-common.secrets.keycloakClientSecret.value="$(KEYCLOAK_CLIENT_SECRET)" \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(INFRA_CLOUD_KUSTOMIZE)

deploy-cloud:
	helm upgrade --install -n nico-rest nico-rest \
		$(NICO_REST_CHART) --wait --timeout 10m \
		-f helm/values/nico-rest.yaml \
		--set nico-rest-api.config.keycloak.externalBaseURL=https://keycloak-rhbk-operator.$(CLUSTER_DOMAIN) \
		--set nico-rest-common.secrets.keycloakClientSecret.value="$(KEYCLOAK_CLIENT_SECRET)" \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(CLOUD_KUSTOMIZE)

# All-in-one cloud deployment - runs prereqs, infra, and app in sequence
# Inlined to ensure same secret is used for both helm commands
deploy-all-cloud: deploy-prereqs helm-dep-build
	@echo "=========================================="
	@echo "Deploying Cloud Infrastructure"
	@echo "=========================================="
	helm upgrade --install -n nico-rest nico-rest-infra \
		helm/infra-cloud/ \
		--create-namespace --wait --timeout 10m \
		--set nico-rest-common.secrets.keycloakClientSecret.value="$(KEYCLOAK_CLIENT_SECRET)" \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(INFRA_CLOUD_KUSTOMIZE)
	@echo ""
	@echo "=========================================="
	@echo "Deploying Cloud Application"
	@echo "=========================================="
	helm upgrade --install -n nico-rest nico-rest \
		$(NICO_REST_CHART) --wait --timeout 10m \
		-f helm/values/nico-rest.yaml \
		--set nico-rest-api.config.keycloak.externalBaseURL=https://keycloak-rhbk-operator.$(CLUSTER_DOMAIN) \
		--set nico-rest-common.secrets.keycloakClientSecret.value="$(KEYCLOAK_CLIENT_SECRET)" \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(CLOUD_KUSTOMIZE)
	@echo ""
	$(MAKE) patch-keycloak-route
	$(MAKE) bootstrap-org
	@echo "✅ Cloud deployment complete!"

patch-keycloak-route:
	@echo "=== Patching Keycloak route with CA certificate ==="
	@CA=$$(oc get secret nico-root-ca-secret -n cert-manager \
		-o jsonpath='{.data.tls\.crt}' | base64 -d) && \
	oc patch route keycloak -n rhbk-operator \
		--type merge -p "$$(jq -n --arg ca "$$CA" '{"spec":{"tls":{"destinationCACertificate":$$ca}}}')"
	@echo "=== Keycloak route patched ==="

bootstrap-org:
	@echo "=== Bootstrapping NICo organization ==="
	@API_URL="https://nico-rest-api-nico-rest.$(CLUSTER_DOMAIN)" && \
	KC_URL="https://keycloak-rhbk-operator.$(CLUSTER_DOMAIN)" && \
	_ADMIN_USER=$$(oc get secret keycloak-admin-secret -n rhbk-operator \
		-o jsonpath='{.data.username}' | base64 -d) && \
	_ADMIN_PASS=$$(oc get secret keycloak-admin-secret -n rhbk-operator \
		-o jsonpath='{.data.password}' | base64 -d) && \
	_ADMIN_TOKEN=$$(curl -sk -X POST "$$KC_URL/realms/master/protocol/openid-connect/token" \
		-d grant_type=password -d client_id=admin-cli \
		-d "username=$$_ADMIN_USER" -d "password=$$_ADMIN_PASS" | jq -r .access_token) && \
	_CLIENT_UUID=$$(curl -sk -H "Authorization: Bearer $$_ADMIN_TOKEN" \
		"$$KC_URL/admin/realms/nico/clients?clientId=ncx-service" | jq -r '.[0].id') && \
	_CLIENT_SECRET=$$(curl -sk -H "Authorization: Bearer $$_ADMIN_TOKEN" \
		"$$KC_URL/admin/realms/nico/clients/$$_CLIENT_UUID" | jq -r .secret) && \
	TOKEN=$$(curl -sk -X POST "$$KC_URL/realms/nico/protocol/openid-connect/token" \
		--data-urlencode "grant_type=client_credentials" \
		--data-urlencode "client_id=ncx-service" \
		--data-urlencode "client_secret=$$_CLIENT_SECRET" \
		| jq -r .access_token) && \
	{ [ -n "$$API_URL" ] && [ -n "$$TOKEN" ] && [ "$$TOKEN" != null ] || \
		{ echo "ERROR: API_URL or TOKEN not set"; exit 1; }; } && \
	curl -sk -H "Authorization: Bearer $$TOKEN" \
		"$$API_URL/v2/org/ncx/nico/infrastructure-provider/current" | jq . && \
	curl -sk -H "Authorization: Bearer $$TOKEN" \
		"$$API_URL/v2/org/ncx/nico/tenant/current" | jq .
	@echo "=== Organization bootstrapped ==="

# =============================================================================
# Deploy — Site Profile
# =============================================================================

deploy-site-infra: helm-dep-build
	@echo "=== Vault topology: $(VAULT_MODE) (detected $(NODE_COUNT) schedulable node(s)) ==="
	helm upgrade --install -n nico-system nico-site-infra \
		helm/infra-site/ \
		-f helm/values/infra-site.yaml \
		--create-namespace --timeout 15m \
		$(VAULT_OVERRIDES)

vault-init:
	@echo "=== Initializing Vault (one-time) ===" && \
	NS=nico-system && \
	V=vault-0 && \
	echo "Waiting for Vault pod..." && \
	until oc get pod $$V -n $$NS -o jsonpath='{.status.phase}' 2>/dev/null | grep -q Running; do sleep 5; done && \
	if oc exec $$V -n $$NS -- vault status -tls-skip-verify -format=json 2>/dev/null | grep -q '"initialized".*true'; then \
		echo "Vault already initialized" && \
		if oc exec $$V -n $$NS -- vault status -tls-skip-verify -format=json 2>/dev/null | grep -q '"sealed".*true'; then \
			echo "Unsealing..." && \
			UK=$$(oc get secret vault-unseal-secret -n $$NS -o jsonpath='{.data.unseal-key}' | base64 -d) && \
			oc exec $$V -n $$NS -- vault operator unseal -tls-skip-verify "$$UK"; \
		fi && \
		RT=$$(oc get secret vault-unseal-secret -n $$NS -o jsonpath='{.data.root-token}' | base64 -d); \
	else \
		echo "Initializing Vault..." && \
		INIT=$$(oc exec $$V -n $$NS -- vault operator init -tls-skip-verify -key-shares=1 -key-threshold=1 -format=json) && \
		UK=$$(echo "$$INIT" | python3 -c "import json,sys; print(json.load(sys.stdin)['unseal_keys_b64'][0])") && \
		RT=$$(echo "$$INIT" | python3 -c "import json,sys; print(json.load(sys.stdin)['root_token'])") && \
		echo "Unsealing..." && \
		oc exec $$V -n $$NS -- vault operator unseal -tls-skip-verify "$$UK" && \
		oc create secret generic vault-unseal-secret -n $$NS \
			--from-literal=unseal-key="$$UK" --from-literal=root-token="$$RT" --from-literal=token="$$RT" \
			--dry-run=client -o yaml | oc apply -f - && \
		echo "Restarting Vault for postStart auto-unseal..." && \
		oc delete pod $$V -n $$NS && sleep 10 && \
		until oc exec $$V -n $$NS -- vault status -tls-skip-verify -format=json 2>/dev/null | grep -q '"sealed".*false'; do sleep 5; done; \
	fi && \
	echo "Ensuring all Vault Raft replicas are unsealed..." && \
	UK=$$(oc get secret vault-unseal-secret -n $$NS -o jsonpath='{.data.unseal-key}' | base64 -d) && \
	for pod in $$(oc get pods -n $$NS -l app.kubernetes.io/name=vault -o jsonpath='{.items[*].metadata.name}'); do \
		if oc exec $$pod -n $$NS -- vault status -tls-skip-verify -format=json 2>/dev/null | grep -q '"sealed".*true'; then \
			echo "Unsealing $$pod (postStart only auto-unseals on pod (re)start, and only $$V is restarted above)..." && \
			oc exec $$pod -n $$NS -- vault operator unseal -tls-skip-verify "$$UK" >/dev/null; \
		fi; \
	done && \
	echo "=== Configuring Vault ===" && \
	oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true && \
		vault secrets enable -path=secrets kv-v2 2>/dev/null || true && \
		printf '{\"UsernamePassword\":{\"username\":\"root\",\"password\":\"0penBmc\"}}' | vault kv put secrets/machines/all_dpus/factory_default/bmc-metadata-items/root - && \
		printf '{\"UsernamePassword\":{\"username\":\"\",\"password\":\"bluefield\"}}' | vault kv put secrets/machines/all_dpus/factory_default/uefi-metadata-items/auth - && \
		printf '{\"UsernamePassword\":{\"username\":\"root\",\"password\":\"0penBmc\"}}' | vault kv put secrets/machines/bmc/site/root - && \
		printf '{\"UsernamePassword\":{\"username\":\"\",\"password\":\"bluefield\"}}' | vault kv put secrets/machines/all_dpus/site_default/uefi-metadata-items/auth - && \
		printf '{\"UsernamePassword\":{\"username\":\"\",\"password\":\"bluefield\"}}' | vault kv put secrets/machines/all_hosts/site_default/uefi-metadata-items/auth - && \
		vault secrets enable -path=nicoca pki 2>/dev/null || true && \
		vault secrets tune -max-lease-ttl=87600h nicoca" && \
	echo "Importing CA into Vault PKI..." && \
	CA_CERT=$$(oc get secret nico-root-ca-secret -n cert-manager -o jsonpath='{.data.tls\.crt}' | base64 -d) && \
	CA_KEY=$$(oc get secret nico-root-ca-secret -n cert-manager -o jsonpath='{.data.tls\.key}' | base64 -d) && \
	echo "$$CA_CERT" > /tmp/vault-ca-bundle.pem && echo "$$CA_KEY" >> /tmp/vault-ca-bundle.pem && \
	oc cp /tmp/vault-ca-bundle.pem $$NS/$$V:/tmp/ca-bundle.pem -c vault && rm /tmp/vault-ca-bundle.pem && \
	oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true && \
		vault write nicoca/config/ca pem_bundle=@/tmp/ca-bundle.pem && \
		vault write nicoca/roles/nico-cluster allow_any_name=true allowed_uri_sans='spiffe://*' max_ttl=720h ttl=720h key_type=ec key_bits=256 require_cn=false use_csr_common_name=true && \
		echo 'Creating nico-cli-client PKI role for nico-admin-cli client certs...' && \
		vault write nicoca/roles/nico-cli-client allow_any_name=true enforce_hostnames=false client_flag=true server_flag=false max_ttl=24h ttl=1h key_type=ec key_bits=256 ou=nico-cli-client && \
		vault auth enable kubernetes 2>/dev/null || true && \
		vault write auth/kubernetes/config kubernetes_host=https://\$$KUBERNETES_SERVICE_HOST:\$$KUBERNETES_SERVICE_PORT && \
		echo 'path \"nicoca/sign/nico-cluster\" { capabilities = [\"create\", \"update\"] }' | vault policy write cert-manager-nico-policy - && \
		vault write auth/kubernetes/role/cert-manager-nico-issuer bound_service_account_names=cert-manager-vault-nicoca-issuer bound_service_account_namespaces=cert-manager policies=cert-manager-nico-policy ttl=1h && \
		echo 'path \"nicoca*\" { capabilities = [\"read\", \"list\"] } path \"nicoca/sign/nico-cluster\" { capabilities = [\"create\", \"update\"] } path \"nicoca/issue/nico-cluster\" { capabilities = [\"create\", \"update\"] } path \"secrets/data/*\" { capabilities = [\"read\", \"list\"] } path \"secrets/data/machines*\" { capabilities = [\"create\", \"read\", \"patch\", \"list\", \"update\", \"delete\"] } path \"secrets/data/machines/*\" { capabilities = [\"create\", \"read\", \"patch\", \"list\", \"update\", \"delete\"] } path \"secrets/metadata/machines/*\" { capabilities = [\"delete\"] } path \"secrets/destroy/machines/*\" { capabilities = [\"delete\"] } path \"secrets/data/ufm/*\" { capabilities = [\"create\", \"read\", \"patch\", \"list\", \"update\", \"delete\"] } path \"secrets/data/nmxm/*\" { capabilities = [\"create\", \"read\", \"patch\", \"list\", \"update\", \"delete\"] } path \"secrets/data/bgp/*\" { capabilities = [\"create\", \"read\", \"patch\", \"list\", \"update\", \"delete\"] }' | vault policy write nico-vault-policy - && \
		vault write auth/kubernetes/role/nico-api bound_service_account_names=nico-api bound_service_account_namespaces=nico-system policies=nico-vault-policy ttl=1h && \
		vault auth enable approle 2>/dev/null || true && \
		vault write auth/approle/role/nico token_policies=nico-vault-policy token_ttl=1h token_max_ttl=4h" && \
	echo "Creating AppRole credentials..." && \
	ROLE_ID=$$(oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true; vault read -field=role_id auth/approle/role/nico/role-id") && \
	SECRET_ID=$$(oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true; vault write -f -field=secret_id auth/approle/role/nico/secret-id") && \
	oc patch secret nico-vault-approle-tokens -n $$NS --type=merge \
		-p "{\"stringData\":{\"VAULT_ROLE_ID\":\"$$ROLE_ID\",\"VAULT_SECRET_ID\":\"$$SECRET_ID\"}}" && \
	echo "Creating Flow PSM/NSM tokens..." && \
	PSM_TOKEN=$$(oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true; \
		echo 'path \"secrets/data/psm/*\" { capabilities = [\"create\",\"read\",\"update\",\"delete\",\"list\"] } path \"secrets/metadata/psm/*\" { capabilities = [\"read\",\"list\",\"delete\"] } path \"nicoca/sign/nico-cluster\" { capabilities = [\"create\",\"update\"] }' | vault policy write psm-vault-policy - >/dev/null && \
		vault token create -orphan -policy=psm-vault-policy -period=24h -field=token") && \
	NSM_TOKEN=$$(oc exec $$V -n $$NS -- sh -c "export VAULT_TOKEN=$$RT VAULT_SKIP_VERIFY=true; \
		echo 'path \"secrets/data/nsm/*\" { capabilities = [\"create\",\"read\",\"update\",\"delete\",\"list\"] } path \"secrets/metadata/nsm/*\" { capabilities = [\"read\",\"list\",\"delete\"] } path \"nicoca/sign/nico-cluster\" { capabilities = [\"create\",\"update\"] }' | vault policy write nsm-vault-policy - >/dev/null && \
		vault token create -orphan -policy=nsm-vault-policy -period=24h -field=token") && \
	oc create secret generic psm-vault-token -n $$NS --from-literal=token="$$PSM_TOKEN" --dry-run=client -o yaml | oc apply -f - && \
	oc create secret generic nsm-vault-token -n $$NS --from-literal=token="$$NSM_TOKEN" --dry-run=client -o yaml | oc apply -f - && \
	echo "Creating cert-manager Vault SA..." && \
	oc create sa cert-manager-vault-nicoca-issuer -n cert-manager --dry-run=client -o yaml | oc apply -f - && \
	echo '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"vault-nicoca-issuer-token","namespace":"cert-manager","annotations":{"kubernetes.io/service-account.name":"cert-manager-vault-nicoca-issuer"}},"type":"kubernetes.io/service-account-token"}' | oc apply -f - && \
	echo "Creating vault-nico-issuer ClusterIssuer..." && \
	CA_B64=$$(oc get secret nico-root-ca-secret -n cert-manager -o jsonpath='{.data.ca\.crt}') && \
	echo "{\"apiVersion\":\"cert-manager.io/v1\",\"kind\":\"ClusterIssuer\",\"metadata\":{\"name\":\"vault-nico-issuer\"},\"spec\":{\"vault\":{\"path\":\"nicoca/sign/nico-cluster\",\"server\":\"https://vault.nico-system.svc:8200\",\"caBundle\":\"$$CA_B64\",\"auth\":{\"kubernetes\":{\"role\":\"cert-manager-nico-issuer\",\"mountPath\":\"/v1/auth/kubernetes\",\"secretRef\":{\"name\":\"vault-nicoca-issuer-token\",\"key\":\"token\"}}}}}}" | oc apply -f - && \
	echo "=== Vault fully configured ==="

ADMIN_CERT_DIR := $(HOME)/.nico

# Issue a short-lived (24h) client certificate from Vault PKI for
# nico-admin-cli. The cert's issuer CN (nico-root-ca) must be listed in
# nico-api's auth.additionalIssuerCns for the internal RBAC to recognize
# it as ForgeAdminCLI. Run after vault-init; re-run when the cert expires.
vault-admin-cert:
	@echo "=== Issuing nico-admin-cli client certificate ===" && \
	NS=nico-system && \
	V=vault-0 && \
	RT=$$(oc get secret vault-unseal-secret -n $$NS -o jsonpath='{.data.root-token}' | base64 -d) && \
	mkdir -p "$(ADMIN_CERT_DIR)" && \
	CERT_JSON=$$(oc exec $$V -n $$NS -c vault -- sh -c " \
		VAULT_ADDR=https://vault.nico-system:8200 \
		VAULT_CACERT=/tmp/ca-bundle.pem \
		VAULT_TOKEN=$$RT \
		vault write -format=json nicoca/issue/nico-cli-client \
			common_name=nico-admin ttl=24h") && \
	echo "$$CERT_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(d['certificate'])" > $(ADMIN_CERT_DIR)/admin-tls.crt && \
	echo "$$CERT_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(d['private_key'])" > $(ADMIN_CERT_DIR)/admin-tls.key && \
	echo "$$CERT_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin)['data']; print(d['issuing_ca'])" > $(ADMIN_CERT_DIR)/admin-ca.crt && \
	chmod 600 $(ADMIN_CERT_DIR)/admin-tls.key && \
	echo "Certificate written to $(ADMIN_CERT_DIR)/admin-tls.{crt,key,ca.crt} (valid 24h)"

# nico-ssh-console-rs expects a pre-existing `ssh-host-key` Secret that no
# chart in this repo creates.
ensure-ssh-host-key:
	@oc get secret ssh-host-key -n nico-system >/dev/null 2>&1 || ( \
		TMPDIR=$$(mktemp -d) && \
		trap "rm -rf $$TMPDIR" EXIT && \
		ssh-keygen -t ed25519 -N "" -f "$$TMPDIR/ssh_host_ed25519_key" -q && \
		oc create namespace nico-system --dry-run=client -o yaml | oc apply -f - && \
		oc create secret generic ssh-host-key -n nico-system \
			--from-file=ssh_host_ed25519_key="$$TMPDIR/ssh_host_ed25519_key" \
			--from-file=ssh_host_ed25519_key_pub="$$TMPDIR/ssh_host_ed25519_key.pub" \
	)

deploy-site: ensure-ssh-host-key patch-vendor
	@# extraDnsNames[0]: legacy DPU agent compatibility (issue #2823).
	@# extraDnsNames[1]: passthrough route hostname so nico-admin-cli can
	@#   connect via the route without TLS hostname mismatch (the server cert
	@#   must include the route's FQDN in its SANs).
	helm upgrade --install -n nico-system nico-core \
		$(NICO_CORE_CHART) --wait --timeout 10m \
		-f helm/values/nico-core.yaml $(SITE_CONFIG_FLAG) \
		--set 'nico-api.certificate.extraDnsNames[0]=carbide-api.forge' \
		--set 'nico-api.certificate.extraDnsNames[1]=nico-api-grpc-nico-system.$(CLUSTER_DOMAIN)' \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(SITE_KUSTOMIZE)
	@# Create a passthrough route for nico-admin-cli gRPC access (HTTP/2
	@# requires passthrough — edge/reencrypt downgrades to HTTP/1.1).
	@oc get route nico-api-grpc -n nico-system >/dev/null 2>&1 || \
		oc create route passthrough nico-api-grpc --service=nico-api --port=grpc -n nico-system

# Site configuration
SITE_NAME ?=
SITE_DESCRIPTION ?= Managed by Helm
KC_URL := https://keycloak-rhbk-operator.$(CLUSTER_DOMAIN)
API_URL := https://nico-rest-api-nico-rest.$(CLUSTER_DOMAIN)

deploy-site-agent:
ifndef SITE_ID
ifndef SITE_NAME
	$(error Usage: make deploy-site-agent SITE_NAME=<name> or make deploy-site-agent SITE_ID=<existing-uuid>)
endif
endif
	@SITE_ID_VAL="$(SITE_ID)"; \
	if [ -z "$$SITE_ID_VAL" ]; then \
		echo "=== Acquiring service-account token ===" && \
		_ADMIN_USER=$$(oc get secret keycloak-admin-secret -n rhbk-operator \
			-o jsonpath='{.data.username}' | base64 -d) && \
		_ADMIN_PASS=$$(oc get secret keycloak-admin-secret -n rhbk-operator \
			-o jsonpath='{.data.password}' | base64 -d) && \
		_ADMIN_TOKEN=$$(curl -sk -X POST "$(KC_URL)/realms/master/protocol/openid-connect/token" \
			-d grant_type=password -d client_id=admin-cli \
			-d "username=$$_ADMIN_USER" -d "password=$$_ADMIN_PASS" | jq -r .access_token) && \
		_CLIENT_UUID=$$(curl -sk -H "Authorization: Bearer $$_ADMIN_TOKEN" \
			"$(KC_URL)/admin/realms/nico/clients?clientId=ncx-service" | jq -r '.[0].id') && \
		_CLIENT_SECRET=$$(curl -sk -H "Authorization: Bearer $$_ADMIN_TOKEN" \
			"$(KC_URL)/admin/realms/nico/clients/$$_CLIENT_UUID" | jq -r .secret) && \
		TOKEN=$$(curl -sk -X POST "$(KC_URL)/realms/nico/protocol/openid-connect/token" \
			--data-urlencode "grant_type=client_credentials" \
			--data-urlencode "client_id=ncx-service" \
			--data-urlencode "client_secret=$$_CLIENT_SECRET" \
			| jq -r .access_token) && \
		{ [ -n "$$TOKEN" ] && [ "$$TOKEN" != null ] || { echo "ERROR: failed to acquire token"; exit 1; }; } && \
		echo "=== Bootstrapping org ===" && \
		curl -sk -H "Authorization: Bearer $$TOKEN" \
			"$(API_URL)/v2/org/ncx/nico/service-account/current" > /dev/null && \
		echo "=== Creating site: $(SITE_NAME) ===" && \
		SITE_JSON=$$(curl -sk -X POST -H "Authorization: Bearer $$TOKEN" \
			-H "Content-Type: application/json" \
			-d '{"name":"$(SITE_NAME)","description":"$(SITE_DESCRIPTION)"}' \
			"$(API_URL)/v2/org/ncx/nico/site") && \
		SITE_ID_VAL=$$(echo "$$SITE_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])") && \
		OTP=$$(echo "$$SITE_JSON" | python3 -c "import json,sys; print(json.load(sys.stdin)['registrationToken'])") && \
		echo "Site ID: $$SITE_ID_VAL" && \
		echo "=== Creating namespace and bootstrap secret ===" && \
		oc create namespace nico-system 2>/dev/null || true && \
		CA_CERT=$$(oc get secret nico-root-ca-secret -n cert-manager \
			-o jsonpath='{.data.ca\.crt}' | base64 -d) && \
		oc delete secret site-registration -n nico-system 2>/dev/null || true && \
		oc create secret generic site-registration \
			-n nico-system \
			--from-literal=site-uuid="$$SITE_ID_VAL" \
			--from-literal=otp="$$OTP" \
			--from-literal=creds-url=https://nico-rest-site-manager.nico-rest:8100/v1/sitecreds \
			--from-literal=cacert="$$CA_CERT"; \
	fi && \
	echo "=== Deploying site-agent ===" && \
	helm upgrade --install -n nico-system nico-rest-site-agent \
		$(NICO_SITE_AGENT_CHART) --wait --timeout 5m \
		-f helm/values/nico-rest-site-agent.yaml \
		--set envConfig.CLUSTER_ID=$$SITE_ID_VAL \
		--set envConfig.TEMPORAL_SUBSCRIBE_NAMESPACE=$$SITE_ID_VAL \
		--set bootstrap.enabled=true

# =============================================================================
# Deploy — NICo Flow (standalone chart, vendor >= v2.4.0-pr)
# =============================================================================

# Flow moved out of the Core umbrella chart into its own chart at v2.4.0-pr
# (commit 845351a4a "feat(helm): make core NICo components mandatory"). It
# provides rack-level asset management (trays, power sequencing, firmware,
# validation) and backs the REST /tray, /rack and /task endpoints.
#
# Prerequisites (already satisfied by a default deploy-all-site):
#   - database `flow` on nico-site-pg, with the uuid-ossp/pg_trgm/btree_gin
#     extensions (site-infra chart, flow.enabled=true)
#   - Temporal namespace `flow` (infra-cloud chart)
#
# The DB credentials secret: the chart reads key `username` from
# database.flow.credentialsSecret, but Crunchy PGO emits `user` — and the
# pguser secret lives in nico-system, not in the flow namespace. The target
# creates a translated copy (flow-db-credentials) ONLY when it does not
# already exist: helm/infra-site/templates/flow-creds-eso.yaml can also own
# it via a ClusterExternalSecret (after a `make deploy-site-infra`), and
# whichever provisioned it first keeps it (the CES uses creationPolicy
# Merge, so there is no ownership fight).
#
# The namespace is pre-created WITH the Helm ownership metadata of the
# nico-flow release: Helm 3 refuses to adopt an existing namespace without
# it ("invalid ownership metadata"), and the secret must exist before the
# Deployment starts. The nico-flow chart applies the same namespace on
# install (with resource-policy: keep), so the flow chart remains its only
# Helm owner.
deploy-flow:
	@oc create namespace flow 2>/dev/null || true && \
	oc label namespace flow nico.nvidia.com/managed=true app.kubernetes.io/managed-by=Helm --overwrite && \
	oc annotate namespace flow meta.helm.sh/release-name=nico-flow meta.helm.sh/release-namespace=flow --overwrite && \
	if ! oc get secret flow-db-credentials -n flow >/dev/null 2>&1; then \
		echo "Creating flow-db-credentials (wrapper of nico-site-pg-pguser-nico)..." && \
		oc get secret nico-site-pg-pguser-nico -n nico-system -o json | \
			jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp, .metadata.managedFields, .metadata.ownerReferences) | .metadata.namespace = "flow" | .metadata.name = "flow-db-credentials" | .data.username = .data.user' | \
			oc apply -f -; \
	else \
		echo "flow-db-credentials already present — skipping (ESO may own it)"; \
	fi && \
	helm upgrade --install -n flow nico-flow \
		$(NICO_FLOW_CHART) --wait --timeout 5m \
		-f helm/values/nico-flow.yaml && \
	oc rollout status deployment/flow -n flow --timeout=120s && \
	echo "✓ Flow ready (gRPC: flow.flow.svc.cluster.local:50051)"

# Reconnect the site-1 site-agent to Flow. Kept separate from deploy-flow on
# purpose: it re-deploys the production site-agent, so it stays a deliberate
# step. The site UUID is read from the site-registration secret, and every
# previous --set is re-specified because helm upgrade drops them.
#
# The chart renders envConfig into a ConfigMap consumed via envFrom, so the
# StatefulSet pod template does not change and the helm upgrade alone does
# NOT restart the pod — the running agent keeps its old environment. An
# explicit rollout restart is required for FLOW_GRPC_ENABLED to take effect.
flow-agent:
	@SITE_ID_VAL=$$(oc get secret site-registration -n nico-system \
		-o jsonpath='{.data.site-uuid}' | base64 -d) && \
	{ [ -n "$$SITE_ID_VAL" ] || { echo "ERROR: site-registration secret not found in nico-system"; exit 1; }; } && \
	echo "=== Enabling Flow on the site-agent (site $$SITE_ID_VAL) ===" && \
	helm upgrade --install -n nico-system nico-rest-site-agent \
		$(NICO_SITE_AGENT_CHART) --wait --timeout 5m \
		-f helm/values/nico-rest-site-agent.yaml \
		--set envConfig.CLUSTER_ID="$$SITE_ID_VAL" \
		--set envConfig.TEMPORAL_SUBSCRIBE_NAMESPACE="$$SITE_ID_VAL" \
		--set envConfig.FLOW_GRPC_ENABLED="true" \
		--set bootstrap.enabled=true && \
	oc rollout restart statefulset/nico-rest-site-agent -n nico-system && \
	oc rollout status statefulset/nico-rest-site-agent -n nico-system --timeout=120s && \
	echo "✓ site-agent connected to flow.flow.svc.cluster.local"

deploy-all-site: deploy-site-infra vault-init deploy-site

# =============================================================================
# CRC (single-node) — overrides for local development on CodeReady Containers
# =============================================================================

CRC_VAULT_OVERRIDES := --set vault.server.ha.enabled=false \
	--set vault.server.standalone.enabled=true \
	--set-string 'vault.server.standalone.config=listener "tcp" { address = "[::]:8200"\n tls_cert_file = "/vault/userconfig/vault-tls/tls.crt"\n tls_key_file = "/vault/userconfig/vault-tls/tls.key"\n tls_client_ca_file = "/vault/userconfig/vault-tls/ca.crt"\n}\nstorage "file" { path = "/vault/data" }\ndisable_mlock = true'

deploy-cloud-infra-crc: helm-dep-build
	helm upgrade --install -n nico-rest nico-rest-infra \
		helm/infra-cloud/ \
		--create-namespace --wait --timeout 10m \
		--post-renderer $(POST_RENDERER) --post-renderer-args $(INFRA_CLOUD_KUSTOMIZE)

deploy-site-infra-crc: helm-dep-build
	helm upgrade --install -n nico-system nico-site-infra \
		helm/infra-site/ \
		--create-namespace --wait --timeout 15m \
		$(CRC_VAULT_OVERRIDES)

deploy-all-cloud-crc: deploy-prereqs deploy-cloud-infra-crc deploy-cloud
deploy-all-site-crc: deploy-site-infra-crc vault-init deploy-site

# =============================================================================
# Status and Cleanup
# =============================================================================

status:
	@echo "=== Operators ===" && \
	echo "cert-manager:  $$(oc get pods -n cert-manager --no-headers 2>&1 | grep -c Running) running" && \
	echo "rhbk-operator: $$(oc get pods -n rhbk-operator --no-headers 2>&1 | grep -c Running) running" && \
	echo "pgo:           $$(oc get pods -n openshift-operators --no-headers 2>&1 | grep -c 'pgo.*Running') running" && \
	echo "" && \
	echo "=== Cloud (nico-rest) ===" && \
	oc get pods -n nico-rest --no-headers 2>&1 | \
		awk '{count[$$3]++} END {for (s in count) printf "%s: %d  ", s, count[s]; print ""}' && \
	echo "" && \
	echo "=== Keycloak ===" && \
	oc get pods -n rhbk-operator --no-headers 2>&1 | \
		awk '{count[$$3]++} END {for (s in count) printf "%s: %d  ", s, count[s]; print ""}' && \
	echo "" && \
	echo "=== Site (nico-system) ===" && \
	oc get pods -n nico-system --no-headers 2>/dev/null | \
		awk '{count[$$3]++} END {for (s in count) printf "%s: %d  ", s, count[s]; print ""}' || \
	echo "(not deployed)" && \
	echo "" && \
	echo "=== Flow (flow) ===" && \
	oc get pods -n flow --no-headers 2>/dev/null | \
		awk '{count[$$3]++} END {for (s in count) printf "%s: %d  ", s, count[s]; print ""}' || \
	echo "(not deployed)"

## reset-dpu-endpoint BMC_IP=<ip> — Re-trigger preingestion for a static-IP DPU whose
## preingestion_state is stuck at "complete" but has no machine record (e.g. after a
## site-pg crash). Resets the forge explored_endpoint back to initial state so
## site-explorer runs the full preingestion cycle again.
reset-dpu-endpoint:
	@[ -n "$(BMC_IP)" ] || { echo "Usage: make reset-dpu-endpoint BMC_IP=<ip>"; exit 1; }
	$(eval _SITE_PG_POD := $(shell oc get pods -n nico-system \
	  -l postgres-operator.crunchydata.com/role=master \
	  --no-headers -o custom-columns=NAME:.metadata.name 2>/dev/null | head -1))
	$(eval _NICO_PASS := $(shell oc get secret nico-site-pg-pguser-nico -n nico-system \
	  -o jsonpath='{.data.password}' | base64 -d))
	@echo "Resetting preingestion state for $(BMC_IP) on pod $(_SITE_PG_POD)..."
	oc exec $(_SITE_PG_POD) -n nico-system -c database -- \
	  env PGPASSWORD="$(_NICO_PASS)" psql -U nico -d nico -h 127.0.0.1 -c \
	  "UPDATE explored_endpoints \
	   SET preingestion_state = '{\"state\": \"initial\"}'::jsonb, \
	       exploration_requested = true \
	   WHERE address = '$(BMC_IP)';" 2>&1
	@echo "Done — site-explorer will re-run preingestion for $(BMC_IP) within ~2 minutes."

# =============================================================================
# Upgrade
# =============================================================================
# Upgrades are forward-only (no downgrade support once migrations run): run
# `make pre-upgrade backup-upgrade` first, keep the operator watching between
# phases, and use the logical dumps as the recovery point of last resort.
# =============================================================================

# NOTE: ':=' (not '?=') — simply-expanded so the timestamp is evaluated once
# at parse time; with '?=' every reference would re-run date and the final
# `ls` would point at a directory created a minute later (hit in the first
# run of the 2.4 upgrade). Override on the command line still works.
BACKUP_DIR := backups/upgrade-$(shell date +%Y%m%d-%H%M%S)
UPGRADE_NAMESPACES := nico-system nico-rest flow temporal vault
SITE_DBS ?= nico flow nico_site2
CLOUD_DBS ?= nico temporal temporal_visibility keycloak

# pre-upgrade: sanity gates — aborts on unhealthy pods or missing releases.
pre-upgrade:
	@echo "=== Pre-upgrade sanity ===" && \
	oc whoami >/dev/null 2>&1 || { echo "ERROR: oc not logged in"; exit 1; }; \
	for ns in $(UPGRADE_NAMESPACES); do \
		bad=$$(oc get pods -n $$ns --no-headers 2>/dev/null | grep -vE "Running|Completed" | wc -l); \
		if [ "$$bad" != "0" ]; then \
			echo "ERROR: $$bad unhealthy pod(s) in $$ns — resolve before upgrading:"; \
			oc get pods -n $$ns --no-headers | grep -vE "Running|Completed"; exit 1; \
		fi; \
	done && \
	echo "✓ all namespaces healthy"

# backup-upgrade: vault unseal keys, VIP baseline, and logical dumps of both
# PostgreSQL clusters. Restoring means recreating from SQL — expect downtime
# proportional to size. For a faster physical restore also run
# `make backup-pgbackrest` (needs the manual-backup stanza this repo patches in).
backup-upgrade:
	@mkdir -p $(BACKUP_DIR) && umask 077 && \
	echo "=== Backing up to $(BACKUP_DIR) ===" && \
	oc get secret vault-unseal-secret -n nico-system -o json > $(BACKUP_DIR)/vault-unseal-secret.json && \
	echo "✓ vault unseal keys (contains the root token — keep offline, delete local copy after storing)" && \
	oc get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}{"/"}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' > $(BACKUP_DIR)/pre-vips.txt && \
	echo "✓ VIP baseline" && \
	_NICO_PASS=$$(oc get secret nico-site-pg-pguser-nico -n nico-system -o jsonpath='{.data.password}' | base64 -d) && \
	_SITE_PG_POD=$$(oc get pods -n nico-system -l postgres-operator.crunchydata.com/role=master -o jsonpath='{.items[0].metadata.name}') && \
	for db in $(SITE_DBS); do \
		oc exec $$_SITE_PG_POD -n nico-system -c database -- \
			env PGPASSWORD="$$_NICO_PASS" pg_dump -U nico -d $$db -h 127.0.0.1 > $(BACKUP_DIR)/site-$$db.sql \
			&& echo "✓ site/$$db" || echo "⚠ site/$$db FAILED (does it exist?)"; \
	done && \
	_CLOUD_PASS=$$(oc get secret nico-cloud-pg-pguser-nico -n nico-rest -o jsonpath='{.data.password}' | base64 -d) && \
	_CLOUD_PG_POD=$$(oc get pods -n nico-rest -l postgres-operator.crunchydata.com/role=master -o jsonpath='{.items[0].metadata.name}') && \
	for db in $(CLOUD_DBS); do \
		oc exec $$_CLOUD_PG_POD -n nico-rest -c database -- \
			env PGPASSWORD="$$_CLOUD_PASS" pg_dump -U nico -d $$db -h 127.0.0.1 > $(BACKUP_DIR)/cloud-$$db.sql \
			&& echo "✓ cloud/$$db" || echo "⚠ cloud/$$db FAILED (does it exist?)"; \
	done && \
	ls -la $(BACKUP_DIR)/ && \
	echo "" && echo "Backups complete. Now run: make upgrade-apps"

# backup-pgbackrest: trigger a physical full backup of the site PG cluster.
# Requires spec.backups.pgbackrest.manual (repoName: repo1) — applied
# idempotently here — and the trigger annotation only works when that stanza
# exists (PGO 5.8 silently ignores it otherwise).
backup-pgbackrest:
	@oc patch postgrescluster nico-site-pg -n nico-system --type=merge \
		-p '{"spec":{"backups":{"pgbackrest":{"manual":{"repoName":"repo1","options":["--type=full"]}}}}}' && \
	oc annotate postgrescluster nico-site-pg -n nico-system \
		postgres-operator.crunchydata.com/pgbackrest-backup="$(shell date +%s)" --overwrite && \
	echo "Watching for the backup job (Ctrl-C once Complete):" && \
	oc get jobs -n nico-system -w

# upgrade-apps: the four application releases in dependency order, close in
# time (mixed versions across the Temporal proxy chain fail as silent
# workflow timeouts). Cloud before site: the cloud owns the workflow
# definitions and the site registration (see README steps 1-3 vs 4-7).
# Infra releases (Crunchy, Vault, Keycloak, Temporal) are NOT touched —
# they are owned by deploy-site-infra / deploy-cloud-infra and unaffected
# by vendor pin moves.
#
# NOTE: the site-agent step is `flow-agent`, NOT `deploy-site-agent` — helm
# upgrade drops --set values that are not re-specified, and only flow-agent
# re-specifies FLOW_GRPC_ENABLED=true (dropping it breaks every /tray call
# with "unable to find workflow type: InvokeFlowGRPC").
upgrade-apps: pre-upgrade
	$(MAKE) deploy-cloud
	$(MAKE) deploy-site
	$(MAKE) deploy-flow
	$(MAKE) flow-agent
	@echo "" && echo "✅ Upgrade deployed — run: make post-upgrade"

# post-upgrade: cluster-side verification battery. API-level checks (tray
# list, validation, NSG) need a fresh $TOKEN — see utils/keycloak_token_gen.sh.
post-upgrade:
	@echo "=== Post-upgrade verification ===" && \
	unhealthy=0; \
	for ns in $(UPGRADE_NAMESPACES); do \
		bad=$$(oc get pods -n $$ns --no-headers 2>/dev/null | grep -vE "Running|Completed" | wc -l); \
		if [ "$$bad" != "0" ]; then echo "⚠ $$ns: $$bad unhealthy"; unhealthy=1; oc get pods -n $$ns --no-headers | grep -vE "Running|Completed"; fi; \
	done; \
	[ "$$unhealthy" = "0" ] && echo "✓ all namespaces healthy" || echo "⚠ resolve unhealthy pods before proceeding"; \
	oc logs -n nico-system nico-rest-site-agent-0 --since=1h 2>/dev/null | grep -q "Successfully registered InvokeFlowGRPC workflow and activity" \
		&& echo "✓ site-agent: InvokeFlowGRPC registered" \
		|| echo "⚠ site-agent: InvokeFlowGRPC NOT in logs (last 1h) — check oc logs -f nico-rest-site-agent-0 -n nico-system"; \
	oc get images -o name >/dev/null 2>&1; \
	echo "" && echo 'Manual checks (need $$TOKEN from utils/keycloak_token_gen.sh, $$SITE1 and $$API_URL set):' && \
	echo '  curl -sk -H "Authorization: Bearer $$TOKEN" "$$API_URL/v2/org/ncx/nico/machine?siteId=$$SITE1" | jq ". | length"' && \
	echo '  curl -sk -H "Authorization: Bearer $$TOKEN" "$$API_URL/v2/org/ncx/nico/tray?siteId=$$SITE1" | jq -r ".[].type" | sort | uniq -c' && \
	echo '  curl -sk -H "Authorization: Bearer $$TOKEN" "$$API_URL/v2/org/ncx/nico/tray/validation?siteId=$$SITE1" | jq ".totalDiffs,.matchCount"' && \
	echo "and diff VIPs against the baseline in $(BACKUP_DIR)/pre-vips.txt"

undeploy:
	bash cleanup.sh
