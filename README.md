# mlops-lab-onprem-bootstrap
Bootstrap repository for provisioning and initializing an on-prem Kubernetes cluster (Multipass + Kubespray in Docker)

## Quickstart

1. **pre-reqs**
   * ssh key - ensure `~/.ssh/id_rsa` exists and its public key is in `/home/ubuntu/.ssh/authorized_keys` on `cp1,w1,w2`

### option A – one command
```bash
make up
```

* runs doctor → inventory.from_multipass → hosts.update → cluster.create → kubeconfig.merge
* result - cluster up and kubeconfig merged into ~/.kube/config (context: kubernetes-admin@cluster.local)

### option B – step by step

1. **refresh inventory (VM IPs)**
```bash
   make inventory.from_multipass
```

2. **update /etc/hosts (maps control-plane IP to api.lab)**
```bash
   make hosts.update
```

3. **environment check**
```bash
   make doctor
```

4. **create cluster**
```bash
   make cluster.create
```

5. **merge kubeconfig (use api.lab endpoint)**
```bash
   make kubeconfig.merge
```

6. **verify**
```bash
   kubectx              # should show/select: kubernetes-admin@cluster.local
   kubectl get nodes -o wide
```

## usage & maintenance

* after VM restart - run `make inventory.from_multipass` and `make hosts.update`, then `kubectl get nodes`
* if kubectl fails with cert/endpoint errors - run `make fix_certs` then `make kubeconfig.merge`
* to rebuild from scratch - run `make cluster.reset` then follow Quickstart

## structure

* `provision/` - kubespray inventory, group vars, and cluster config
* `bootstrap/argocd/` - argocd install and app-of-apps manifests (optional, not used in quickstart)
* `Makefile` - automation targets (doctor, inventory, hosts, cluster, kubeconfig, fix_certs, up)