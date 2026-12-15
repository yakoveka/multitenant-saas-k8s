# Runbook

Commands that change the cluster host, in the order they were run. Each entry: date, pinned version, the
exact command, and how it was verified. Hostnames and addresses are placeholders (`<node>`, `<lan-cidr>`).

## Prerequisites (workstation)

- `kubectl`, `helm`, `kubeconform`, and `kubeseal` for Sealed Secrets.
- `git config core.hooksPath .githooks` and `git config leakcheck.patterns <path>` once per clone.

## Cluster install

**k3s v1.37.3+k3s1, single node.** Run and verified 2026-12-15: every check below passed, and the services
already on the node stayed healthy. The node's available memory dropped by about 650 MiB with only the add-ons running.

Notes from the run:
- If the node already has Docker, the installer skips the `ctr` symlink because Docker's containerd ships one.
  Plain `ctr` then talks to Docker's containerd; use `sudo k3s ctr` for the cluster's images.
- This version also installs the Gateway API CRDs (`helm-install-gateway-api-crd` Job) alongside Traefik.

Design: nothing new listens on `0.0.0.0`. The API (6443) is reachable from the LAN only, through ufw. Every
NodePort is loopback-only, so ingress traffic reaches Traefik only through a tunnel running on the node itself.
Why: hostPort, NodePort and LoadBalancer traffic is DNAT'd and goes through the FORWARD chain, which ufw does not
filter (the same as Docker-published ports). Only k3s's own settings can fence it.

| Setting | Why |
|---|---|
| `bind-address`, `node-ip` = the LAN IP | 6443 and 10250 listen on the LAN IP (plus loopback), not on `0.0.0.0` or a VPN interface |
| `flannel-backend: host-gw` | No VXLAN device and no UDP 8472 socket; enough on a single node |
| `disable: [servicelb]` | No hostPort load balancer on 80/443 |
| `kube-proxy-arg: nodeport-addresses=127.0.0.1/32` | NodePorts only on loopback (the default is every address) |
| Traefik `service.spec.type: NodePort`, web on 30080 | Chart v40+ key; the old `service.type` is silently ignored |
| `write-kubeconfig-name: k3s-homelab` | Names the kubeconfig cluster, user and context instead of `default` |

Sources: k3s source at tag `v1.37.3+k3s1`, the k3s-io/docs repo (commit `7acbb09`), upstream kube-proxy
`v1.37.3` flags, traefik-helm-chart `v42.4.1` `values.yaml`.

### 0. Baseline (node)

```sh
sudo ss -tlnp > ~/k3s-ss-tcp-before.txt
sudo ss -ulnp > ~/k3s-ss-udp-before.txt
sudo docker ps --format '{{.Names}}\t{{.Status}}' > ~/k3s-docker-before.txt
```

### 1. Firewall (node)

```sh
LAN_CIDR='<lan-cidr>'
sudo ufw allow from "$LAN_CIDR" to any port 6443 proto tcp comment 'k3s api LAN only'
sudo ufw allow from 10.42.0.0/16 to any comment 'k3s pods'       # k3s default; leak-check: allow
sudo ufw allow from 10.43.0.0/16 to any comment 'k3s services'   # k3s default; leak-check: allow
sudo ufw status numbered
```

The pod and service CIDRs are the k3s defaults; the docs' UFW section asks for them because pods reach the API
through the node IP, which lands in INPUT. Check they don't overlap Docker, VPN or LAN subnets on your node.

### 2. Config files (node, before the first start)

```sh
NODE_IP='<node-ip>'
sudo mkdir -p /etc/rancher/k3s /var/lib/rancher/k3s/server/manifests
sudo tee /etc/rancher/k3s/config.yaml >/dev/null <<EOF
bind-address: ${NODE_IP}
node-ip: ${NODE_IP}
flannel-backend: host-gw
disable:
  - servicelb
kube-proxy-arg:
  - nodeport-addresses=127.0.0.1/32
write-kubeconfig-name: k3s-homelab
EOF
sudo tee /var/lib/rancher/k3s/server/manifests/traefik-config.yaml >/dev/null <<'EOF'
apiVersion: helm.cattle.io/v1
kind: HelmChartConfig
metadata:
  name: traefik
  namespace: kube-system
spec:
  valuesContent: |-
    service:
      spec:
        type: NodePort
    ports:
      web:
        nodePort: 30080
EOF
sudo cat /etc/rancher/k3s/config.yaml
```

`websecure` gets an auto-assigned NodePort, also loopback-only. TLS ends in front of the tunnel.

### 3. Install (node)

The script is fetched from the pinned tag and checked against the `install.sh.sha256sum` published next to it.
The script then checks the k3s binary against the release's `sha256sum-<arch>.txt`.

```sh
curl -sfL 'https://raw.githubusercontent.com/k3s-io/k3s/v1.37.3%2Bk3s1/install.sh' -o /tmp/k3s-install.sh
echo 'ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b  /tmp/k3s-install.sh' | sha256sum -c -
INSTALL_K3S_VERSION='v1.37.3+k3s1' sh /tmp/k3s-install.sh
```

### 4. Verify on the node

The add-ons install through Helm Jobs after the node is Ready. Wait for Traefik first, or the Traefik checks
below race it (`NotFound`, curl `000`). If `deploy/traefik` doesn't exist yet, retry after ~30 s.

```sh
sudo k3s kubectl -n kube-system rollout status deploy/traefik --timeout=300s
sudo k3s kubectl get nodes -o wide                  # Ready, INTERNAL-IP = <node-ip>
sudo k3s kubectl get pods -A                        # Running/Completed; no svclb-* pods
sudo k3s kubectl -n kube-system get svc traefik     # NodePort, 80:30080
sudo ss -tlnp | diff ~/k3s-ss-tcp-before.txt -      # new: 6443/10250 on <node-ip> and 127.0.0.1 only
sudo ss -ulnp | diff ~/k3s-ss-udp-before.txt -      # nothing on 8472
ip link show flannel.1                              # "does not exist"
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:30080   # 404 from Traefik
sudo docker ps --format '{{.Names}}\t{{.Status}}' | diff ~/k3s-docker-before.txt -   # only uptime changes
```

Then check each existing service on the node through its own health endpoint.

### 5. Kubeconfig (workstation)

With `bind-address` set, k3s writes `https://<node-ip>:6443` into its kubeconfig, and the node IP is in the
serving certificate's SANs, so the file works from the LAN as is. It holds the cluster-admin client key: keep it
`0600` and out of git.

```sh
ssh -t <node> 'sudo install -m 600 -o "$USER" /etc/rancher/k3s/k3s.yaml ~/k3s-homelab.yaml'
scp <node>:k3s-homelab.yaml ~/.kube/k3s-homelab.yaml && ssh <node> rm k3s-homelab.yaml   # relative path: an unquoted ~ expands locally
chmod 600 ~/.kube/k3s-homelab.yaml
export KUBECONFIG=~/.kube/k3s-homelab.yaml          # or merge it into ~/.kube/config
kubectl config get-contexts                          # k3s-homelab
kubectl get nodes                                    # Ready
```

### 6. Verify from the workstation

```sh
nc -vz -G 3 <node-ip> 6443      # open
nc -vz -G 3 <node-ip> 10250     # refused or timeout (ufw)
nc -vz -G 3 <node-ip> 30080     # refused or timeout (loopback-only NodePort)
nc -vz -G 3 <node-ip> 80        # refused or timeout (no servicelb)
```

### Rollback

```sh
/usr/local/bin/k3s-uninstall.sh
sudo systemctl restart docker     # k3s-killall rewrites the iptables ruleset; let Docker re-assert its rules
sudo ufw status numbered          # then `sudo ufw delete <n>` for the three k3s rules
```
