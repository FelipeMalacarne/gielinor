DEC_SECRETS := $(shell find . -name "*.dec.yaml" 2>/dev/null)
ENC_SECRETS  := $(shell find . -name "secrets.yaml" 2>/dev/null)

CLUSTER ?= saradomin
TF_DIR := terraform
AGE_KEY_FILE ?= /var/lib/sops-age/keys.txt
ARGOCD_APP ?= zamorak-root
CERT_MANAGER_RESOURCES := clusters/saradomin/infrastructure/cert-manager/issuers

.PHONY: apply delete cert-manager-issuers bootstrap-argocd argocd-apps argocd-status encrypt decrypt tf-init tf-plan tf-apply prometheus-alerts prometheus-alerts-check

apply: ## Deploy saradomin with kustomize
	@test "$(CLUSTER)" = "saradomin" || { echo "zamorak is managed by Argo CD; commit to main and wait for reconciliation" >&2; exit 2; }
	kubectx $(CLUSTER)
	kustomize build --enable-alpha-plugins --enable-exec "clusters/$(CLUSTER)/" | kubectl apply -f -
	$(MAKE) --no-print-directory cert-manager-issuers

cert-manager-issuers: ## Apply the saradomin ClusterIssuers and wildcard Certificate, which Argo CD does not manage
	@test "$(CLUSTER)" = "saradomin" || { echo "cert-manager-issuers supports only CLUSTER=saradomin" >&2; exit 2; }
	kubectl --context="$(CLUSTER)" wait --for=create --timeout=10m crd/certificates.cert-manager.io
	kubectl --context="$(CLUSTER)" wait --for=condition=Established --timeout=10m crd/certificates.cert-manager.io
	kubectl --context="$(CLUSTER)" wait --for=create --timeout=10m crd/clusterissuers.cert-manager.io
	kubectl --context="$(CLUSTER)" wait --for=condition=Established --timeout=10m crd/clusterissuers.cert-manager.io
	kubectl --context="$(CLUSTER)" -n cert-manager wait --for=create --timeout=10m deployment/cert-manager
	kubectl --context="$(CLUSTER)" -n cert-manager wait --for=create --timeout=10m deployment/cert-manager-webhook
	kubectl --context="$(CLUSTER)" -n cert-manager wait --for=create --timeout=10m deployment/cert-manager-cainjector
	kubectl --context="$(CLUSTER)" -n cert-manager rollout status deployment/cert-manager --timeout=10m
	kubectl --context="$(CLUSTER)" -n cert-manager rollout status deployment/cert-manager-webhook --timeout=10m
	kubectl --context="$(CLUSTER)" -n cert-manager rollout status deployment/cert-manager-cainjector --timeout=10m
	kustomize build --enable-alpha-plugins --enable-exec "$(CERT_MANAGER_RESOURCES)" | kubectl --context="$(CLUSTER)" apply -f -

delete: ## Delete saradomin resources rendered by kustomize
	@test "$(CLUSTER)" = "saradomin" || { echo "zamorak is managed by Argo CD; remove resources from Git and let Argo CD prune them" >&2; exit 2; }
	kubectx $(CLUSTER)
	kustomize build --enable-alpha-plugins --enable-exec "clusters/$(CLUSTER)/" | kubectl delete -f -

bootstrap-argocd: ## Bootstrap Argo CD; AGE_KEY_FILE defaults to the system SOPS age key
	@test -n "$(AGE_KEY_FILE)" || { echo "AGE_KEY_FILE must point to the SOPS age private key" >&2; exit 2; }
	@test -r "$(AGE_KEY_FILE)" || { echo "AGE_KEY_FILE is not readable: $(AGE_KEY_FILE)" >&2; exit 2; }
	kubectl --context="$(CLUSTER)" create namespace argocd --dry-run=client -o yaml | kubectl --context="$(CLUSTER)" apply -f -
	kubectl --context="$(CLUSTER)" -n argocd create secret generic argocd-ksops-age-key --from-file=keys.txt="$(AGE_KEY_FILE)" --dry-run=client -o yaml | kubectl --context="$(CLUSTER)" apply -f -
	@if test "$(CLUSTER)" = "saradomin"; then \
		SOPS_AGE_KEY_FILE="$(AGE_KEY_FILE)" kustomize build --enable-alpha-plugins --enable-exec clusters/saradomin/ | kubectl --context="$(CLUSTER)" apply -f -; \
		kubectl --context="$(CLUSTER)" wait --for=create --timeout=5m crd/applications.argoproj.io; \
		kubectl --context="$(CLUSTER)" wait --for=condition=Established --timeout=5m crd/applications.argoproj.io; \
		kubectl --context="$(CLUSTER)" apply -f clusters/saradomin/argocd/root-application.yaml; \
	elif test "$(CLUSTER)" = "zamorak"; then \
		kustomize build clusters/zamorak/infrastructure/argocd | kubectl --context="$(CLUSTER)" apply -f -; \
		kubectl --context="$(CLUSTER)" wait --for=create --timeout=5m crd/appprojects.argoproj.io; \
		kubectl --context="$(CLUSTER)" wait --for=condition=Established --timeout=5m crd/appprojects.argoproj.io; \
		kubectl --context="$(CLUSTER)" wait --for=create --timeout=5m crd/applications.argoproj.io; \
		kubectl --context="$(CLUSTER)" wait --for=condition=Established --timeout=5m crd/applications.argoproj.io; \
	else \
		echo "bootstrap-argocd supports only CLUSTER=saradomin or CLUSTER=zamorak" >&2; exit 2; \
	fi
	kubectl --context="$(CLUSTER)" -n argocd wait --for=create --timeout=10m deployment/argocd-repo-server
	kubectl --context="$(CLUSTER)" -n argocd wait --for=create --timeout=10m deployment/argocd-server
	kubectl --context="$(CLUSTER)" -n argocd rollout status deployment/argocd-repo-server --timeout=10m
	kubectl --context="$(CLUSTER)" -n argocd rollout status deployment/argocd-server --timeout=10m
	@if test "$(CLUSTER)" = "zamorak"; then kubectl --context="$(CLUSTER)" apply -f clusters/zamorak/argocd/root-application.yaml; fi
	@if test "$(CLUSTER)" = "saradomin"; then $(MAKE) --no-print-directory cert-manager-issuers; fi

argocd-apps: ## List zamorak Argo CD Applications
	@test "$(CLUSTER)" = "zamorak" || { echo "argocd-apps supports only CLUSTER=zamorak" >&2; exit 2; }
	kubectl --context="$(CLUSTER)" -n argocd get applications.argoproj.io

argocd-status: ## Show an Argo CD Application; ARGOCD_APP defaults to zamorak-root
	@test "$(CLUSTER)" = "zamorak" || { echo "argocd-status supports only CLUSTER=zamorak" >&2; exit 2; }
	kubectl --context="$(CLUSTER)" -n argocd get application.argoproj.io "$(ARGOCD_APP)" -o yaml

# ── Observability ────────────────────────────────────────
PROMETHEUS_ALERTS := clusters/saradomin/infrastructure/observability/prometheus-alerts.py

prometheus-alerts: ## Regenerate the saradomin Grafana rules from the kube-prometheus-stack chart
	$(PROMETHEUS_ALERTS)

prometheus-alerts-check: ## Fail when prometheus-alerts.yaml diverges from the chart and values
	$(PROMETHEUS_ALERTS) --check

# ── Terraform ────────────────────────────────────────────
tf-init:
	@. ./r2-secrets.sh && terraform -chdir=$(TF_DIR) init

tf-plan:
	@. ./r2-secrets.sh && terraform -chdir=$(TF_DIR) plan

tf-apply:
	@. ./r2-secrets.sh && terraform -chdir=$(TF_DIR) apply

# ── Secrets ──────────────────────────────────────────────
encrypt: ## Encrypt all *.dec.yaml → secrets.yaml
	@for f in $(DEC_SECRETS); do \
		out=$$(dirname "$$f")/secrets.yaml; \
		echo "Encrypting $$f → $$out"; \
		sops -e "$$f" > "$$out"; \
	done

decrypt: ## Decrypt all secrets.yaml → *.dec.yaml
	@for f in $(ENC_SECRETS); do \
		out=$$(dirname "$$f")/$$(basename "$$f" .yaml).dec.yaml; \
		echo "Decrypting $$f → $$out"; \
		sops -d "$$f" > "$$out"; \
	done
