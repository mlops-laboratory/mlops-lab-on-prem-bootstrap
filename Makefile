KUBE_VERSION ?= 1.30.0
KSPRAY_TAG   ?= v2.28.0
CLUSTER      ?= onprem
SSH_USER     ?= ubuntu
SSH_KEY      ?= $(HOME)/.ssh/id_k8s
INV_DIR      := $(PWD)/provision/inventory/$(CLUSTER)
export KUBECONFIG := $(INV_DIR)/artifacts/admin.conf

.PHONY: \
  doctor \
  compute.multipass \
  inventory.from_multipass \
  hosts.update \
  loadbalancer.haproxy \
  cluster.create \
  cluster.reset \
  kubeconfig.merge \
  fix_certs \
  up \
  bootstrap.argocd

# ------------------------------------------------------------------------------
# 0. Environment sanity check
# ------------------------------------------------------------------------------

doctor:
	@command -v docker >/dev/null || { echo "❌ Install Docker"; exit 1; }
	@command -v multipass >/dev/null || { echo "❌ Install Multipass"; exit 1; }
	@command -v jq >/dev/null || { echo "❌ Install jq"; exit 1; }
	@[ -n "$(SSH_KEY)" ] && [ -f "$(SSH_KEY)" ] || { echo "❌ Set SSH_KEY=~/.ssh/<your_key> (found '$(SSH_KEY)')"; exit 1; }
	@echo "✅ Environment check passed (Docker, Multipass, jq, SSH key OK)"

# ------------------------------------------------------------------------------
# 1. Compute (Multipass lab): VMs + SSH + /etc/hosts + basic validation
# ------------------------------------------------------------------------------

compute.multipass:
	@if [ ! -f "$(SSH_KEY)" ]; then \
	  echo "🔑 SSH key $(SSH_KEY) not found, generating..."; \
	  ssh-keygen -t rsa -b 4096 -N "" -f "$(SSH_KEY)"; \
	fi
	@echo "==> Launching Multipass VMs (lb1, cp1, w1, w2) if missing..."
	@for n in lb1 cp1 w1 w2; do \
	  if ! multipass info $$n >/dev/null 2>&1; then \
	    case $$n in \
	      lb1) multipass launch 22.04 --name lb1 --memory 1G --disk 5G --cpus 1 ;; \
	      cp1) multipass launch 22.04 --name cp1 --memory 2G --disk 10G --cpus 2 ;; \
	      w1)  multipass launch 22.04 --name w1  --memory 2G --disk 10G --cpus 2 ;; \
	      w2)  multipass launch 22.04 --name w2  --memory 2G --disk 10G --cpus 2 ;; \
	    esac; \
	  fi; \
	done
	@echo "==> Installing SSH keys on all nodes..."
	@for n in lb1 cp1 w1 w2; do \
	  multipass exec $$n -- sudo mkdir -p /home/ubuntu/.ssh; \
	  multipass transfer $(SSH_KEY).pub $$n:/tmp/id_k8s.pub; \
	  multipass exec $$n -- sudo bash -c 'cat /tmp/id_k8s.pub >> /home/ubuntu/.ssh/authorized_keys'; \
	  multipass exec $$n -- sudo chown -R ubuntu:ubuntu /home/ubuntu/.ssh; \
	  multipass exec $$n -- sudo chmod 700 /home/ubuntu/.ssh; \
	  multipass exec $$n -- sudo chmod 600 /home/ubuntu/.ssh/authorized_keys; \
	done
	@$(MAKE) hosts.update
	@echo "==> Validating SSH connectivity..."
	@for n in cp1 w1 w2; do \
	  echo "=== $$n ==="; \
	  ssh -i $(SSH_KEY) -o StrictHostKeyChecking=no ubuntu@$$n "hostname && uptime" || exit 1; \
	done
	@echo "✅ Compute environment (Multipass lab) is ready."

# update /etc/hosts on your laptop from Multipass IPs (lb1, cp1, w1, w2 + api.lab)
hosts.update:
	@echo "==> Updating local /etc/hosts (requires sudo)..."
	@for n in lb1 cp1 w1 w2; do \
	  ip=$$(multipass info $$n --format json | jq -r ".info[\"$$n\"].ipv4[0]"); \
	  sudo sed -i.bak "/[[:space:]]$$n$$/d" /etc/hosts; \
	  echo "$$ip $$n" | sudo tee -a /etc/hosts > /dev/null; \
	done; \
	ip_lb=$$(multipass info lb1 --format json | jq -r '.info.lb1.ipv4[0]'); \
	sudo sed -i.bak "/[[:space:]]api.lab$$/d" /etc/hosts; \
	echo "$$ip_lb api.lab" | sudo tee -a /etc/hosts > /dev/null; \
	echo "✅ /etc/hosts updated (lb1→api.lab, cp1, w1, w2)"

# ------------------------------------------------------------------------------
# 2. Load balancer (HAProxy on lb1 for Kubernetes API)
# ------------------------------------------------------------------------------

loadbalancer.haproxy:
	@echo "==> Installing HAProxy on lb1..."
	@multipass exec lb1 -- bash -lc 'sudo apt-get update -y && sudo apt-get install -y haproxy'
	@echo "==> Configuring HAProxy for Kubernetes API..."
	@IP_CP1=$$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
	multipass exec lb1 -- sudo bash -lc "printf \"global\n    log /dev/log local0\n    log /dev/log local1 notice\n    daemon\ndefaults\n    log     global\n    mode    tcp\n    timeout connect 5000\n    timeout client  50000\n    timeout server  50000\nfrontend kubernetes-api\n    bind *:6443\n    mode tcp\n    option tcplog\n    default_backend kubernetes-api\nbackend kubernetes-api\n    mode tcp\n    balance roundrobin\n    server cp1 $$IP_CP1:6443 check\n\" > /etc/haproxy/haproxy.cfg && systemctl restart haproxy"
	@echo "✅ HAProxy configured: api.lab:6443 → $$IP_CP1:6443"

# ------------------------------------------------------------------------------
# 3. Kubespray: inventory + cluster create/reset + kubeconfig
# ------------------------------------------------------------------------------

# generate inventory from Multipass VMs
inventory.from_multipass:
	@IP_CP1=$$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
	IP_W1=$$(multipass info w1 --format json | jq -r '.info.w1.ipv4[0]'); \
	IP_W2=$$(multipass info w2 --format json | jq -r '.info.w2.ipv4[0]'); \
	mkdir -p $(INV_DIR); \
	printf '%s\n' \
	  'all:' \
	  '  hosts:' \
	  "    cp1: { ansible_host: $$IP_CP1, ip: $$IP_CP1, access_ip: $$IP_CP1 }" \
	  "    w1:  { ansible_host: $$IP_W1,  ip: $$IP_W1, access_ip: $$IP_W1 }" \
	  "    w2:  { ansible_host: $$IP_W2,  ip: $$IP_W2, access_ip: $$IP_W2 }" \
	  '  children:' \
	  '    kube_control_plane:' \
	  '      hosts: { cp1: {} }' \
	  '    kube_node:' \
	  '      hosts: { w1: {}, w2: {} }' \
	  '    etcd:' \
	  '      hosts: { cp1: {} }' \
	  '    k8s_cluster:' \
	  '      children: { kube_control_plane: {}, kube_node: {} }' \
	  > $(INV_DIR)/hosts.yaml
	@echo "✅ Inventory written to $(INV_DIR)/hosts.yaml"

# create Kubernetes cluster using Kubespray (in Docker)
cluster.create: doctor inventory.from_multipass
	@docker run --rm -it --network host \
	  -v $(INV_DIR):/inventory \
	  -v $(SSH_KEY):/root/.ssh/id_k8s:ro \
	  -e ANSIBLE_LOG_PATH=/inventory/run.log \
	  -e ANSIBLE_HOST_KEY_CHECKING=False \
	  quay.io/kubespray/kubespray:$(KSPRAY_TAG) bash -lc '\
	    cd /kubespray && \
	    ansible-playbook -i /inventory/hosts.yaml \
	      --become --user $(SSH_USER) \
	      --private-key /root/.ssh/id_k8s \
	      -e kube_version=$(KUBE_VERSION) \
	      -e supplementary_addresses_in_ssl_keys="[\"api.lab\"]" \
	      -vv \
	      cluster.yml \
	  '

# reset cluster cleanly
cluster.reset: doctor inventory.from_multipass
	@docker run --rm -it --network host \
	  -v $(INV_DIR):/inventory \
	  -v $(SSH_KEY):/root/.ssh/id_k8s:ro \
	  -e ANSIBLE_HOST_KEY_CHECKING=False \
	  quay.io/kubespray/kubespray:$(KSPRAY_TAG) bash -lc '\
	    cd /kubespray && \
	    ansible-playbook -i /inventory/hosts.yaml \
	      --become --user $(SSH_USER) \
	      --private-key /root/.ssh/id_k8s \
	      reset.yml \
	  '
	@sudo rm -rf $(INV_DIR)/artifacts
	@echo "✅ Cluster reset completed."

# merge kubeconfig from control plane and point it at api.lab
kubeconfig.merge:
	@echo "Fetching kubeconfig from control plane..."
	@IP_CP1=$$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
	mkdir -p $(INV_DIR)/artifacts; \
	sudo chown -R $$USER $(INV_DIR)/artifacts || true; \
	echo "Copying admin.conf from remote..."; \
	multipass exec cp1 -- sudo cp /etc/kubernetes/admin.conf /home/ubuntu/ && \
	multipass exec cp1 -- sudo chown ubuntu:ubuntu /home/ubuntu/admin.conf; \
	scp -i $(SSH_KEY) -o StrictHostKeyChecking=no ubuntu@$$IP_CP1:/home/ubuntu/admin.conf $(INV_DIR)/artifacts/admin.conf; \
	echo "Patching server endpoint to https://api.lab:6443..."; \
	sed -i.bak 's#https://127\.0\.0\.1:6443#https://api.lab:6443#' $(INV_DIR)/artifacts/admin.conf; \
	echo "Merging with local kubeconfig..."; \
	KUBECONFIG=$$HOME/.kube/config:$(INV_DIR)/artifacts/admin.conf kubectl config view --merge --flatten > $$HOME/.kube/config.new; \
	mv $$HOME/.kube/config.new $$HOME/.kube/config; \
	echo "✅ Kubeconfig merged (context: kubernetes-admin@cluster.local → api.lab)"

# regenerate API server <-> kubelet client certs (rarely needed)
fix_certs:
	@echo "Regenerating API server and kubelet-client certs..."
	@multipass exec cp1 -- sudo bash -lc ' \
	    set -e; cd /etc/kubernetes/ssl; \
	    [ -f ca.crt ] && [ -f ca.key ] || { echo "Missing CA files"; exit 1; }; \
	    openssl genrsa -out apiserver-kubelet-client.key 2048; \
	    openssl req -new -key apiserver-kubelet-client.key -out apiserver-kubelet-client.csr \
	        -subj "/CN=kube-apiserver-kubelet-client/O=system:masters"; \
	    openssl x509 -req -in apiserver-kubelet-client.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
	        -out apiserver-kubelet-client.crt -days 365; \
	    rm -f apiserver-kubelet-client.csr; \
	    systemctl restart kubelet; \
	'
	@echo "✅ Certificates regenerated and kubelet restarted."

# ------------------------------------------------------------------------------
# 4. One-command full bootstrap (lab path)
# ------------------------------------------------------------------------------

up:
	$(MAKE) compute.multipass
	$(MAKE) loadbalancer.haproxy
	$(MAKE) cluster.create
	$(MAKE) kubeconfig.merge
	@echo "🎉 Cluster is up. Try: kubectl get nodes -o wide"

# ------------------------------------------------------------------------------
# Argo CD bootstrap
# ------------------------------------------------------------------------------

bootstrap.argocd:
	@echo "Creating namespace argocd..."
	kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
	@echo "Applying Argo CD install manifest..."
	kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml --validate=false
	@echo "Waiting for Argo CD pods to become available..."
	kubectl -n argocd wait --for=condition=available deployment/argocd-server --timeout=300s
	@echo "Applying root Argo CD Application (App-of-Apps)..."
	@if [ -f "bootstrap/argocd/app-of-apps.yaml" ]; then \
	  kubectl apply -n argocd -f bootstrap/argocd/app-of-apps.yaml; \
	else \
	  echo "⚠️ File bootstrap/argocd/app-of-apps.yaml not found, skipping app-of-apps apply."; \
	fi
	@echo "✅ Argo CD deployed. Check with: kubectl get pods -n argocd"