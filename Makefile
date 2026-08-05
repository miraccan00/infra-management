# infra-management
#
# `make` on its own lists the targets.

SHELL := /bin/bash
.DEFAULT_GOAL := help

CHART      := charts/todo-app
RELEASE    ?= todo
NAMESPACE  ?= todo
PROFILE    ?= prod
HELM_IMAGE := alpine/helm:3.16.3

.PHONY: help
help: ## Show this help
	@echo "infra-management"
	@echo
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "  Variables: RELEASE=$(RELEASE) NAMESPACE=$(NAMESPACE) PROFILE=$(PROFILE)"

# --- lab lifecycle ----------------------------------------------------------

.PHONY: up
up: ## Bring up the whole lab and deploy the app (one command, ~15-20 min)
	./scripts/bootstrap.sh

.PHONY: vms
vms: ## Bring up the VMs only, without deploying
	SKIP_DEPLOY=1 ./scripts/bootstrap.sh

.PHONY: provision
provision: ## Re-run the Ansible playbook (idempotent)
	vagrant ssh control -c "cd /opt/infra/ansible && ansible-playbook site.yml"

.PHONY: addons
addons: ## Install external-secrets, argocd and reloader into the cluster
	./scripts/install-addons.sh

.PHONY: vault-init
vault-init: ## Initialize Vault (MANUAL — you keep the unseal keys)
	./scripts/vault-init.sh

.PHONY: vault-unseal
vault-unseal: ## Unseal Vault (needed after every Vault restart)
	./scripts/vault-unseal.sh

.PHONY: vault-configure
vault-configure: ## Write app secrets to Vault and enable Kubernetes auth
	./scripts/vault-configure.sh

.PHONY: vault-status
vault-status: ## Show Vault seal status
	@vagrant ssh vault -c 'export VAULT_ADDR=https://127.0.0.1:8200 VAULT_CACERT=/opt/vault/tls/vault-ca.crt; vault status' || true

.PHONY: deploy
deploy: ## helm upgrade --install directly (ArgoCD normally does this)
	./scripts/deploy.sh $(TAG)

.PHONY: argocd-ui
argocd-ui: ## Port-forward the ArgoCD UI to https://localhost:8080
	@echo "user: admin   password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
	vagrant ssh control -c "kubectl -n argocd port-forward --address 0.0.0.0 svc/argocd-server 8080:443"

.PHONY: argocd-sync
argocd-sync: ## Force an ArgoCD sync instead of waiting for the poll
	vagrant ssh control -c "kubectl -n argocd patch application todo-app --type merge -p '{\"operation\":{\"initiatedBy\":{\"username\":\"make\"},\"sync\":{\"revision\":\"main\"}}}'"

.PHONY: smoke
smoke: ## Run the smoke tests against the deployed release
	./scripts/smoke-test.sh

.PHONY: verify
verify: ## Verify the infrastructure, including Ansible idempotency
	./scripts/verify-infra.sh

.PHONY: demo-rollout
demo-rollout: ## Prove a config-only change triggers a rollout
	./scripts/demo-config-rollout.sh

.PHONY: down
down: ## Destroy the VMs
	./scripts/teardown.sh

.PHONY: uninstall
uninstall: ## Remove the Helm release, keep the cluster
	./scripts/teardown.sh --release

# --- shell access -----------------------------------------------------------

.PHONY: ssh-control ssh-kind ssh-db
ssh-control: ## SSH to the control node (kubectl and helm live here)
	vagrant ssh control
ssh-kind: ## SSH to the kind host
	vagrant ssh kind
ssh-db: ## SSH to the database host
	vagrant ssh db

.PHONY: status
status: ## Show cluster and release state
	@vagrant ssh control -c "kubectl get nodes -o wide && echo && kubectl -n $(NAMESPACE) get pods -o wide && echo && helm -n $(NAMESPACE) list"

.PHONY: logs
logs: ## Tail application logs
	vagrant ssh control -c "kubectl -n $(NAMESPACE) logs -f -l app.kubernetes.io/name=todo-app --max-log-requests 10"

# --- chart ------------------------------------------------------------------

.PHONY: lint
lint: ## helm lint across every values file
	@for f in "" values-dev.yaml values-prod.yaml; do \
		echo "--- $${f:-values.yaml}"; \
		docker run --rm -v "$$(pwd)/charts:/charts" $(HELM_IMAGE) lint /charts/todo-app \
			$${f:+-f /charts/todo-app/$$f} || exit 1; \
	done

.PHONY: template
template: ## Render the chart to stdout
	@docker run --rm -v "$$(pwd)/charts:/charts" $(HELM_IMAGE) template $(RELEASE) /charts/todo-app \
		-f /charts/todo-app/values-$(PROFILE).yaml --namespace $(NAMESPACE)

.PHONY: validate
validate: ## Validate rendered manifests against Kubernetes schemas
	@mkdir -p .render
	@$(MAKE) --no-print-directory template PROFILE=prod > .render/prod.yaml
	@$(MAKE) --no-print-directory template PROFILE=dev  > .render/dev.yaml
	@docker run --rm -v "$$(pwd)/.render:/r" ghcr.io/yannh/kubeconform:latest \
		-strict -summary -kubernetes-version 1.31.0 -ignore-missing-schemas /r/prod.yaml /r/dev.yaml

# --- linting ----------------------------------------------------------------

.PHONY: yamllint
yamllint: ## Lint YAML
	docker run --rm -v "$$(pwd):/data" -w /data cytopia/yamllint:latest -c .yamllint .

.PHONY: ansible-lint
ansible-lint: ## Lint the Ansible roles and playbook
	docker run --rm -v "$$(pwd):/data" -w /data/ansible \
		ghcr.io/ansible/community-ansible-dev-tools:latest ansible-lint

.PHONY: shellcheck
shellcheck: ## Lint the shell scripts
	docker run --rm -v "$$(pwd):/mnt" -w /mnt koalaman/shellcheck:stable \
		-x -S warning scripts/*.sh scripts/provision/*.sh

.PHONY: lint-all
lint-all: yamllint shellcheck lint validate ## Run every linter
	@echo "all linters passed"

# --- local cluster (no VMs) -------------------------------------------------

.PHONY: kind-up
kind-up: ## Create a kind cluster here with Cilium + Gateway (no Vagrant, needs 6GB+ Docker memory)
	./scripts/create-cluster.sh

.PHONY: kind-deploy
kind-deploy: ## Deploy to the local kind cluster with in-cluster PostgreSQL/Redis
	PROFILE=dev ./scripts/deploy-local.sh

.PHONY: kind-smoke
kind-smoke: ## Smoke test the local kind deployment
	MODE=local ./scripts/smoke-test.sh

.PHONY: kind-gateway
kind-gateway: ## Check the app through the Gateway (Envoy on the node host network)
	@echo "--- healthz through the Gateway ---"
	@curl -sS -H 'Host: todo.local' http://localhost/healthz; echo
	@echo "--- todo list, twice: expect postgresql then redis ---"
	@curl -sS -H 'Host: todo.local' -L http://localhost/todos/ | grep -o 'served from <strong>[a-z]*</strong>' || true
	@curl -sS -H 'Host: todo.local' -L http://localhost/todos/ | grep -o 'served from <strong>[a-z]*</strong>' || true
	@echo "--- unmatched Host: expect 404 ---"
	@curl -sS -o /dev/null -w '%{http_code}\n' -H 'Host: nope.local' http://localhost/healthz

.PHONY: kind-rollout
kind-rollout: ## Prove a config-only change rolls the pods on the local cluster
	MODE=local ./scripts/demo-config-rollout.sh

.PHONY: kind-down
kind-down: ## Delete the local kind cluster
	kind delete cluster --name todo-lab

.PHONY: clean
clean: ## Remove rendered output
	rm -rf .render
