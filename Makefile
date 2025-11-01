KUBE_VERSION ?= 1.30.0
KSPRAY_TAG   ?= v2.28.0
CLUSTER      ?= onprem
SSH_USER     ?= ubuntu
SSH_KEY      ?= $(HOME)/.ssh/id_rsa
INV_DIR      := $(PWD)/provision/inventory/$(CLUSTER)
export KUBECONFIG := $(INV_DIR)/artifacts/admin.conf

.PHONY: doctor inventory.from_multipass hosts.update cluster.create cluster.reset kubeconfig.merge fix_certs up

# Check environment
doctor:
	@command -v docker >/dev/null || (echo "Install Docker" && false)
	@[ -n "$(SSH_KEY)" ] && [ -f "$(SSH_KEY)" ] || (echo "Set SSH_KEY=~/.ssh/<your_key> (found '$(SSH_KEY)')" && false)
	@echo "Environment check passed (Docker + SSH key OK)"

# Generate inventory from Multipass VMs
inventory.from_multipass:
	@command -v jq >/dev/null || (echo "Install jq" && false)
	@IP_CP1=$$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
	IP_W1=$$(multipass info w1 --format json | jq -r '.info.w1.ipv4[0]'); \
	IP_W2=$$(multipass info w2 --format json | jq -r '.info.w2.ipv4[0]'); \
	mkdir -p provision/inventory/onprem; \
	printf '%s\n' \
	  'all:' \
	  '  hosts:' \
	  "    cp1: { ansible_host: $$IP_CP1, ip: $$IP_CP1 }" \
	  "    w1:  { ansible_host: $$IP_W1,  ip: $$IP_W1 }" \
	  "    w2:  { ansible_host: $$IP_W2,  ip: $$IP_W2 }" \
	  '  children:' \
	  '    kube_control_plane:' \
	  '      hosts: { cp1: {} }' \
	  '    kube_node:' \
	  '      hosts: { w1: {}, w2: {} }' \
	  '    etcd:' \
	  '      hosts: { cp1: {} }' \
	  '    k8s_cluster:' \
	  '      children: { kube_control_plane: {}, kube_node: {} }' \
	  > provision/inventory/onprem/hosts.yaml
	@echo "Inventory written to provision/inventory/onprem/hosts.yaml"

# Update /etc/hosts with latest Multipass IPs
hosts.update:
	@for n in cp1 w1 w2; do \
		ip=$$(multipass info $$n --format json | jq -r '.info[].ipv4[0]'); \
		sudo sed -i.bak -e "/[[:space:]]$$n$$/d" -e "\$$a$$ip $$n" /etc/hosts; \
	done; \
	ip=$$(multipass info cp1 --format json | jq -r '.info[].ipv4[0]'); \
	sudo sed -i.bak -e "/[[:space:]]api.lab$$/d" -e "\$$a$$ip api.lab" /etc/hosts; \
	echo "Updated /etc/hosts with latest Multipass IPs."

# Create Kubernetes cluster using Kubespray (in Docker)
cluster.create: doctor
	docker run --rm -it --network host \
	  -v $(INV_DIR):/inventory \
	  -v $(SSH_KEY):/root/.ssh/id_rsa:ro \
	  quay.io/kubespray/kubespray:$(KSPRAY_TAG) bash -lc '\
	    cd /kubespray && \
	    ansible-playbook -i /inventory/hosts.yaml \
	      --become --user $(SSH_USER) \
	      --private-key /root/.ssh/id_rsa \
	      -e kube_version=$(KUBE_VERSION) \
	      cluster.yml \
	  '

# Reset cluster cleanly
cluster.reset: doctor
	docker run --rm -it --network host \
	  -v $(INV_DIR):/inventory \
	  -v $(SSH_KEY):/root/.ssh/id_rsa:ro \
	  quay.io/kubespray/kubespray:$(KSPRAY_TAG) bash -lc '\
	    cd /kubespray && \
	    ansible-playbook -i /inventory/hosts.yaml \
	      --become --user $(SSH_USER) \
	      --private-key /root/.ssh/id_rsa \
	      reset.yml \
	  '

# Merge kubeconfig from control plane
kubeconfig.merge:
	@echo "Fetching kubeconfig from control plane..."
	@IP_CP1=$$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
	echo "Control plane IP: $$IP_CP1"; \
	mkdir -p provision/inventory/onprem/artifacts; \
	echo "Copying admin.conf from remote..."; \
	multipass exec cp1 -- sudo cp /etc/kubernetes/admin.conf /home/ubuntu/ && \
	multipass exec cp1 -- sudo chown ubuntu:ubuntu /home/ubuntu/admin.conf; \
	scp -i $(SSH_KEY) -o StrictHostKeyChecking=no ubuntu@$$IP_CP1:/home/ubuntu/admin.conf provision/inventory/onprem/artifacts/admin.conf; \
	echo "Patching server endpoint to https://api.lab:6443..."; \
	sed -i 's#https://127\.0\.0\.1:6443#https://api.lab:6443#' provision/inventory/onprem/artifacts/admin.conf; \
	echo "Merging with local kubeconfig..."; \
	KUBECONFIG=$$HOME/.kube/config:provision/inventory/onprem/artifacts/admin.conf kubectl config view --merge --flatten > $$HOME/.kube/config.new; \
	mv $$HOME/.kube/config.new $$HOME/.kube/config; \
	echo "Kubeconfig merged successfully (context: kubernetes-admin@cluster.local -> api.lab)"

# Regenerate missing API server and kubelet-client certs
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
	@echo "Certificates regenerated and kubelet restarted."

# Full one-command bootstrap
up:
	make doctor && make inventory.from_multipass && make hosts.update && make cluster.create && make kubeconfig.merge
