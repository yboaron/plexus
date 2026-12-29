CONTROLLER_GEN ?= bin/controller-gen
GOLANGCI_LINT ?= bin/golangci-lint

IMG ?= plexus-controller:latest

##@ General

.PHONY: help
help: ## Display this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_0-9-]+:.*?##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Code Generation

.PHONY: generate
generate: bin/controller-gen ## Generate deepcopy methods, CRD manifests, RBAC, and sync to Helm chart
	$(CONTROLLER_GEN) object:headerFile="hack/boilerplate.go.txt" paths="./api/..."
	$(CONTROLLER_GEN) crd paths="./api/..." output:crd:artifacts:config=config/crd
	$(CONTROLLER_GEN) rbac:roleName=plexus-controller paths="./internal/controller/..." output:rbac:artifacts:config=config/rbac
	cp config/crd/*.yaml helm/plexus/crds/
	@{ \
		printf '# Auto-generated from +kubebuilder:rbac markers. Run "make generate" to update.\n'; \
		printf 'apiVersion: rbac.authorization.k8s.io/v1\n'; \
		printf 'kind: ClusterRole\n'; \
		printf 'metadata:\n'; \
		printf '  name: {{ include "plexus.name" . }}\n'; \
		printf '  labels:\n'; \
		printf '    {{- include "plexus.labels" . | nindent 4 }}\n'; \
		sed -n '/^rules:/,$$p' config/rbac/role.yaml; \
	} > helm/plexus/templates/clusterrole.yaml

.PHONY: manifests
manifests: bin/controller-gen ## Generate CRD manifests only
	$(CONTROLLER_GEN) crd paths="./api/..." output:crd:artifacts:config=config/crd

.PHONY: verify-codegen
verify-codegen: generate ## Verify generated files are up to date
	@if [ -n "$$(git status --porcelain api/ config/crd/ config/rbac/ helm/plexus/crds/ helm/plexus/templates/clusterrole.yaml)" ]; then \
		echo "ERROR: generated files are out of date. Run 'make generate' and commit the result."; \
		git diff api/ config/crd/ config/rbac/ helm/plexus/crds/ helm/plexus/templates/clusterrole.yaml; \
		exit 1; \
	fi

ENVTEST_K8S_VERSION ?= 1.33.x
ENVTEST_ASSETS_DIR  ?= $(shell pwd)/bin/k8s

##@ Development

bin/controller-gen: tools/go.mod tools/go.sum ## Install controller-gen from the tools module
	GOBIN=$(CURDIR)/bin go -C tools install sigs.k8s.io/controller-tools/cmd/controller-gen

bin/golangci-lint: tools/go.mod tools/go.sum ## Install golangci-lint from the tools module
	GOBIN=$(CURDIR)/bin go -C tools install github.com/golangci/golangci-lint/v2/cmd/golangci-lint

.PHONY: fmt
fmt: ## Run go fmt
	go fmt ./...

.PHONY: vet
vet: ## Run go vet
	go vet ./...

.PHONY: lint
lint: fmt vet bin/golangci-lint ## Run linters
	$(GOLANGCI_LINT) run ./...

.PHONY: lint-api
lint-api: bin/golangci-lint ## Run kube-api-linter on API types
	@if [ ! -f bin/golangci-lint-kube-api-linter ] || \
	   [ tools/.custom-gcl.yml -nt bin/golangci-lint-kube-api-linter ]; then \
		echo "Building kube-api-linter..."; \
		mkdir -p bin; \
		case "$(GOLANGCI_LINT)" in \
			/*) ABS_LINT="$(GOLANGCI_LINT)" ;; \
			*/*) ABS_LINT="$(CURDIR)/$(GOLANGCI_LINT)" ;; \
			*) ABS_LINT=$$(command -v $(GOLANGCI_LINT)) ;; \
		esac; \
		cd tools && $$ABS_LINT custom; \
	fi
	bin/golangci-lint-kube-api-linter run --config hack/lint/.golangci-api.yml ./api/...

.PHONY: check test unit
check test unit: ## Run all unit tests. Downloads envtest kube-apiserver/etcd binaries on first run.
	@KUBEBUILDER_ASSETS=$$(go tool setup-envtest use $(ENVTEST_K8S_VERSION) --bin-dir $(ENVTEST_ASSETS_DIR) -p path) || \
		(echo "ERROR: Failed to download envtest binaries. Check network connection and disk space."; exit 1); \
	KUBEBUILDER_ASSETS="$$KUBEBUILDER_ASSETS" go test ./... -coverprofile cover.out -race -v

.PHONY: update-ovnk-crds
update-ovnk-crds: ## Generate OVN-k CRD YAMLs for envtest from the go.mod-pinned module
	hack/update-ovnk-crds.sh

##@ Build

.PHONY: build
build: ## Build controller and CLI binaries
	go build -o bin/plexus-controller ./cmd/controller/
	go build -o bin/kubectl-plexus ./cmd/kubectl-plexus/
	ln -sf kubectl-plexus bin/plexus

.PHONY: run
run: ## Run controller locally against the configured cluster
	go run ./cmd/controller/

.PHONY: docker-build
docker-build: ## Build container image
	docker build -t $(IMG) .

.PHONY: docker-push
docker-push: ## Push container image
	docker push $(IMG)

##@ Deployment

.PHONY: install
install: manifests ## Install CRDs into the configured cluster
	kubectl apply -f config/crd/

.PHONY: uninstall
uninstall: ## Uninstall CRDs from the configured cluster
	kubectl delete -f config/crd/

.PHONY: deploy
deploy: manifests ## Deploy controller to the configured cluster (raw manifests)
	kubectl apply -f config/manager/
	kubectl apply -f config/rbac/

.PHONY: undeploy
undeploy: ## Undeploy controller from the configured cluster (raw manifests)
	kubectl delete -f config/manager/
	kubectl delete -f config/rbac/

.PHONY: helm-install
helm-install: manifests ## Install Plexus via Helm
	helm upgrade --install plexus helm/plexus/

.PHONY: helm-uninstall
helm-uninstall: ## Uninstall Plexus via Helm
	helm uninstall plexus

.PHONY: clean
clean: ## Remove build artifacts
	rm -rf bin/ cover.out

##@ KIND Clusters

OCI_BIN ?= docker
OVN_KUBERNETES_PATH ?= $(shell cd ../ovn-kubernetes 2>/dev/null && pwd)
EXTERNAL_IPAM_OVN_KUBERNETES_PATH ?= $(shell cd ../ovn-kubernetes-ext-ipam 2>/dev/null && pwd)
ATLAS_IPAM_PATH ?= $(shell cd ../atlas-ipam-dev 2>/dev/null && pwd)
EXTERNAL_IPAM_AND ?= cockroach-vpc
EXTERNAL_IPAM_SUBNET ?= db
EXTERNAL_IPAM_CIDR ?= 10.50.0.0/16

# Total kind clusters (hub + spokes). 2 is the default dev environment;
# set CLUSTERS=3 for the CockroachDB one-node-per-cluster demo.
CLUSTERS ?= 2
# Worker nodes per cluster. WORKERS=0 gives single-node clusters, which
# keeps the 3-cluster environment lighter on RAM than the 2-cluster one.
WORKERS ?= 1

.PHONY: kind
kind: ## Create a single-cluster Plexus dev environment with EVPN
	OCI_BIN=$(OCI_BIN) OVN_KUBERNETES_PATH=$(OVN_KUBERNETES_PATH) contrib/plexus-kind.sh

.PHONY: kind-multi
kind-multi: ## Create a multi-cluster (hub + CLUSTERS-1 spokes) dev environment
	OCI_BIN=$(OCI_BIN) OVN_KUBERNETES_PATH=$(OVN_KUBERNETES_PATH) \
	contrib/plexus-kind-multi.sh --spokes $$(($(CLUSTERS)-1)) --workers $(WORKERS)

.PHONY: kind-delete
kind-delete: ## Tear down all Plexus KIND clusters
	@OCI_BIN=$(OCI_BIN) contrib/plexus-kind-multi.sh --delete 2>/dev/null; OCI_BIN=$(OCI_BIN) contrib/plexus-kind.sh --delete 2>/dev/null; true

.PHONY: image-dev
image-dev: ## Build a dev controller image using the local OVN-K replace
	CGO_ENABLED=0 go build -o bin/plexus-controller ./cmd/controller/
	$(OCI_BIN) build -f Dockerfile.dev -t localhost/plexus-controller:dev .

.PHONY: kind-external-ipam
kind-external-ipam: ## Create a CLUSTERS-node kind env with external IPAM and a stretched L2 AND
	OCI_BIN=$(OCI_BIN) \
	OVN_KUBERNETES_PATH=$(EXTERNAL_IPAM_OVN_KUBERNETES_PATH) \
	ATLAS_IPAM_PATH=$(ATLAS_IPAM_PATH) \
	OVN_IMAGE_NAME=localhost/ovn-daemonset-fedora:ext-ipam \
	PLEXUS_IMAGE_NAME=localhost/plexus-controller:ext-ipam \
	IPAM_IMAGE=localhost/atlas-ipam:ext-ipam \
	contrib/plexus-kind-multi.sh --spokes $$(($(CLUSTERS)-1)) --workers $(WORKERS) --external-ipam \
	  --and $(EXTERNAL_IPAM_AND) --subnet $(EXTERNAL_IPAM_SUBNET) --cidr $(EXTERNAL_IPAM_CIDR)

.PHONY: kind-external-ipam-delete
kind-external-ipam-delete: ## Tear down the external IPAM kind environment (any cluster count)
	OCI_BIN=$(OCI_BIN) contrib/plexus-kind-multi.sh --delete

.PHONY: kind-cleanup
kind-cleanup: ## Remove everything the kind demo created, so the next run starts from scratch
	OCI_BIN=$(OCI_BIN) contrib/plexus-kind-clean.sh

.PHONY: kind-cockroachdb
kind-cockroachdb: ## Deploy and verify CockroachDB on the stretched subnet (one node per cluster)
	OCI_BIN=$(OCI_BIN) contrib/cockroachdb.sh --spokes $$(($(CLUSTERS)-1))

.PHONY: kind-cockroachdb-deploy
kind-cockroachdb-deploy: ## Deploy CockroachDB only, without the verify and fail tests
	OCI_BIN=$(OCI_BIN) contrib/cockroachdb.sh --spokes $$(($(CLUSTERS)-1)) deploy

.PHONY: kind-cockroachdb-dns
kind-cockroachdb-dns: ## Re-register the clusterset DNS records (EXCLUDE=<cluster> to leave one out)
	OCI_BIN=$(OCI_BIN) contrib/cockroachdb.sh --spokes $$(($(CLUSTERS)-1)) \
	  $(if $(EXCLUDE),--exclude $(EXCLUDE),) dns

.PHONY: kind-cockroachdb-clean
kind-cockroachdb-clean: ## Remove CockroachDB and undo the CoreDNS patch, leaving the clusters up
	OCI_BIN=$(OCI_BIN) contrib/cockroachdb.sh --spokes $$(($(CLUSTERS)-1)) clean

.PHONY: kind-restart-reconcile
kind-restart-reconcile: ## Verify orphaned external-IPAM allocations are released on cluster-manager restart
	OCI_BIN=$(OCI_BIN) contrib/verify-restart-reconcile.sh \
	  --and $(EXTERNAL_IPAM_AND) --subnet $(EXTERNAL_IPAM_SUBNET) --cidr $(EXTERNAL_IPAM_CIDR)

.PHONY: kind-ipam-mtls
kind-ipam-mtls: ## Verify the external IPAM plugin authenticates callers by certificate
	contrib/verify-ipam-mtls.sh --spokes $$(($(CLUSTERS)-1))

.PHONY: kind-external-ipam-ha
kind-external-ipam-ha: ## Same as kind-external-ipam, but run the IPAM plugin highly available
	OCI_BIN=$(OCI_BIN) \
	OVN_KUBERNETES_PATH=$(EXTERNAL_IPAM_OVN_KUBERNETES_PATH) \
	ATLAS_IPAM_PATH=$(ATLAS_IPAM_PATH) \
	OVN_IMAGE_NAME=localhost/ovn-daemonset-fedora:ext-ipam \
	PLEXUS_IMAGE_NAME=localhost/plexus-controller:ext-ipam \
	IPAM_IMAGE=localhost/atlas-ipam:ext-ipam \
	contrib/plexus-kind-multi.sh --spokes $$(($(CLUSTERS)-1)) --workers $(WORKERS) \
	  --external-ipam --ipam-ha \
	  --and $(EXTERNAL_IPAM_AND) --subnet $(EXTERNAL_IPAM_SUBNET) --cidr $(EXTERNAL_IPAM_CIDR)

.PHONY: kind-ipam-ha
kind-ipam-ha: ## Verify the external IPAM plugin keeps serving, and keeps its state, when a replica dies
	OCI_BIN=$(OCI_BIN) contrib/verify-ipam-ha.sh
