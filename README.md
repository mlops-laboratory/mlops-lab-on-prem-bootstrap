# **mlops-lab-onprem-bootstrap**

Infrastructure-as-Code to bootstrap an on-prem Kubernetes cluster (via Kubespray) and install **Argo CD** for GitOps management

---

## **Setup**

### **1. Prerequisites**

* `~/.ssh/id_k8s` exists and its public key is in `/home/ubuntu/.ssh/authorized_keys` on all nodes (`lb1`, `cp1`, `w1`, `w2`)
* Docker and Multipass installed
* Ubuntu 22.04 images available in Multipass


### **2. Compute**

#### Option A - On-prem / rack setup
- Each server (node) runs Ubuntu with static IP
- Networked via local switch

#### Option B - Local lab via Multipass

1. **Launch VMs**

   ```bash
   sudo snap install multipass

   multipass launch 22.04 --name lb1 --memory 1G --disk 5G --cpus 1   # load balancer
   multipass launch 22.04 --name cp1 --memory 2G --disk 7G --cpus 2   # control plane
   multipass launch 22.04 --name w1  --memory 2G --disk 7G --cpus 2   # worker 1
   multipass launch 22.04 --name w2  --memory 2G --disk 7G --cpus 2   # worker 2
   multipass list
   ```

2. **Add SSH keys for passwordless access**

   ```bash
   ssh-keygen -t rsa -b 4096 -N "" -f ~/.ssh/id_k8s    # if not already present

   for n in lb1 cp1 w1 w2; do
     multipass exec $n -- sudo mkdir -p /home/ubuntu/.ssh
     multipass transfer ~/.ssh/id_k8s.pub $n:/tmp/id_k8s.pub
     multipass exec $n -- sudo bash -c 'cat /tmp/id_k8s.pub >> /home/ubuntu/.ssh/authorized_keys'
     multipass exec $n -- sudo chown -R ubuntu:ubuntu /home/ubuntu/.ssh
     multipass exec $n -- sudo chmod 700 /home/ubuntu/.ssh
     multipass exec $n -- sudo chmod 600 /home/ubuntu/.ssh/authorized_keys
   done
   ```

3. **Update `/etc/hosts`**

   ```bash
   for n in lb1 cp1 w1 w2; do \
     ip=$(multipass info "$n" --format json | jq -r ".info[\"$n\"].ipv4[0]"); \
     sudo sed -i.bak -e "/[[:space:]]$n$/d" -e "\$a$ip $n" /etc/hosts; \
   done; \
   ip_lb=$(multipass info lb1 --format json | jq -r '.info.lb1.ipv4[0]'); \
   sudo sed -i.bak -e "/[[:space:]]api.lab$/d" -e "\$a$ip_lb api.lab" /etc/hosts; \
   echo "✅ /etc/hosts updated with latest Multipass IPs (lb1→api.lab, cp1, w1, w2)"
   ```

4. **Validate SSH**

   ```bash
   for n in cp1 w1 w2; do
     echo "== $n =="
     ssh -i ~/.ssh/id_k8s ubuntu@$n "hostname && uptime"
   done
   ```


### **3. Load balancer**
- HAProxy on `lb1`

1. **Install HAProxy on `lb1`**

   ```bash
   multipass exec lb1 -- bash -lc '
     sudo apt update -y
     sudo apt install haproxy -y
   '
   ```

2. **Configure HAProxy to forward `api.lab:6443` → `cp1:6443`**

   ```bash
   IP_CP1=$(multipass info cp1 --format json | jq -r '.info.cp1.ipv4[0]'); \
   multipass exec lb1 -- sudo bash -c "cat > /etc/haproxy/haproxy.cfg <<EOF
   frontend kubernetes-api
       bind *:6443
       mode tcp
       option tcplog
       default_backend kubernetes-api

   backend kubernetes-api
       mode tcp
       balance roundrobin
       server cp1 ${IP_CP1}:6443 check
   EOF"; \
   multipass exec lb1 -- sudo systemctl restart haproxy
   ```

3. **Quick sanity check (Optional)**
3.1. **HTTP routing via Python**
   - On backend node (cp1):
       
       ```bash
       multipass shell cp1
       python3 -m http.server 6443
       ```
   - On host:
       ```bash
       curl http://api.lab:6443
       ```
       or visit `http://api.lab:6443`. 
       If you see an HTML directory listing, HAProxy routing works.

3.2. **TCP routing via ncat**
- On backend node (cp1):
    ```bash
    multipass shell cp1
    sudo apt install -y ncat
    ncat -l -p 6443
    ```
- On host:
    ```bash
    nc api.lab 6443
    ```
- Type anything in the host terminal - if it appears in cp1’s terminal, HAProxy TCP passthrough works
  

### **4. Clone repo**

```bash
git clone <this-repo-url> mlops-lab-onprem-bootstrap
cd mlops-lab-onprem-bootstrap
```

### **5. Provision Kubernetes with Kubespray**

1. **Generate inventory from Multipass**

   ```bash
   make inventory.from_multipass
   ```

2. **Environment check**

   ```bash
   make doctor
   ```

3. **Create cluster**

   ```bash
   make cluster.create
   ```

4. **Merge kubeconfig (use `api.lab` endpoint via HAProxy)**

   ```bash
   make kubeconfig.merge
   ```

5. **Verify**

   ```bash
   kubectl config get-contexts
   kubectl get nodes -o wide
   ```


### **6. Argo CD**

```bash
curl -L -o bootstrap/argocd/install.yaml \
  https://raw.githubusercontent.com/argoproj/argo-cd/v3.1.9/manifests/install.yaml

make bootstrap.argocd
kubectl get pods -n argocd
```

Access UI:

```bash
kubectl -n argocd port-forward svc/argocd-server 8080:443
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo
```

Then open [https://localhost:8080](https://localhost:8080) (user: `admin`).

---

## **Usage & Maintenance**

* **After VM restart**

  ```bash
  multipass start lb1 cp1 w1 w2
  make inventory.from_multipass
  # re-run the /etc/hosts update snippet from step 2.3
  kubectl get nodes
  ```

* **Reset cluster**

  ```bash
  make cluster.reset
  ```

---

## **Folder Structure**

```bash
.
├── provision/                            # Kubespray + inventory generation
│   ├── inventory/
│   │   └── onprem/
│   │       ├── hosts.yaml                # generated by inventory.from_multipass
│   │       ├── group_vars/               # Kubespray config
│   │       │   └── k8s_cluster/
│   │       │       └── k8s-cluster.yml
│   │       ├── artifacts/                # kubeconfig/admin.conf fetched from cp1
│   │       └── run.log                   # ansible logs from Kubespray
│   └── README.md
│
├── bootstrap/
│   └── argocd/
│       ├── install.yaml                  # pinned ArgoCD manifest
│       └── app-of-apps.yaml
│
├── Makefile                              # automation (inventory, cluster, kubeconfig, etc.)
└── README.md                             # usage guide
```
