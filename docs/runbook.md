# Runbook

Commands that change the cluster host, in the order they were run. Each entry: date, pinned version, the
exact command, and how it was verified. Hostnames and addresses are placeholders (`<node>`, `<lan-cidr>`).
Every workstation block that calls `kubectl` or `kubeseal` starts with `export KUBECONFIG=...`, so each block
works when pasted into a new shell. Without it, `kubectl` falls back to `localhost:8080`.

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

## Argo CD

**Argo CD v3.6.6, non-HA `install.yaml`.** Its images (`argocd`, `dex`, `redis`) all publish `linux/arm64`.
`platform/argocd/` pins the manifest to the release tag, sets `server.insecure: "true"` (TLS ends in front of the
cluster) and adds a Traefik Ingress for the UI on a placeholder host. An overlay patches in the real hostname, and
the browser path is: hostname → access proxy → tunnel on the node → `http://127.0.0.1:30080` → Traefik (routes on
the Host header) → `argocd-server:80`. The `argocd` CLI over gRPC isn't routed; use the UI or `kubectl`.

Run and verified 2026-12-15: every check below passed. The node's available memory dropped by about 680 MiB
(Argo CD's 7 pods plus whoami), and self-heal restored a scaled-to-zero Deployment in 11 s.

Notes from the run:
- The tunnel passed the original Host header through unchanged, so Traefik's Host routing worked without overrides.
- `install.yaml` ships NetworkPolicies for every Argo CD component; k3s enforces them.
- The first sync showed `Unknown` with a ComparisonError (`lookup github.com … server misbehaving`, a SERVFAIL from
  CoreDNS). Argo CD retried about two minutes later and synced. Read `.status.conditions` before changing anything:
  `kubectl -n argocd get application <name> -o jsonpath='{.status.conditions}'`.
- The `kubectl` lines run on the workstation. On the node, plain `kubectl` is k3s's and can't read the root-only
  kubeconfig; use `sudo k3s kubectl` there.

Sources: Argo CD `v3.6.6` docs (`getting_started.md`, `operator-manual/installation.md`, `operator-manual/ingress.md`).

### 1. Install (workstation)

Server-side apply is required: the ApplicationSet CRD exceeds client-side apply's 262 KB annotation limit.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
free -m                                               # on the node: baseline "available"
kubectl get ingressclass                              # traefik (default)
kubectl apply --server-side --force-conflicts -k <overlay>/platform/argocd
kubectl -n argocd wait --for=condition=Available deploy --all --timeout=300s
kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s
kubectl -n argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.server\.insecure}{"\n"}'   # true
kubectl -n argocd get pods                            # all Running
```

### 2. Check the route (node)

```sh
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: <argocd-host>' http://127.0.0.1:30080/   # 200, not 404 or a 3xx
```

A 3xx redirect to HTTPS means `argocd-server` started without `server.insecure`: `kubectl -n argocd rollout restart deploy/argocd-server`.

### 3. Publish the hostname

Put the hostname behind the access proxy first, then point the tunnel at `http://127.0.0.1:30080` (IPv4: the
NodePort listens on `127.0.0.1` only), then create the DNS record. The tunnel must pass the Host header through
unchanged, or Traefik answers 404.

```sh
curl -sI https://<argocd-host> | head -3   # 302 to the access proxy's login page
```

### 4. First login (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

Log in as `admin`, change the password (User Info → Update Password), then delete the initial secret as the docs
advise. Argo CD re-creates it only on demand.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n argocd delete secret argocd-initial-admin-secret
```

### 5. Smoke-test Application (workstation)

`platform/hello/` is a pinned `traefik/whoami` Deployment that Argo CD syncs from this repo's `main` with
automated sync, prune and self-heal.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl apply -f platform/hello/application.yaml
kubectl -n argocd get applications                    # hello  Synced  Healthy
kubectl -n hello get pods                             # whoami 1/1 Running
kubectl -n hello scale deploy/whoami --replicas=0     # drift: self-heal puts it back to 1
kubectl -n hello get deploy whoami -w                 # back to 1/1 once Argo CD sees the drift
free -m                                               # on the node: compare with the baseline
```

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl delete -f platform/hello/application.yaml && kubectl delete namespace hello
kubectl delete -k <overlay>/platform/argocd           # also removes the Argo CD CRDs and every Application
```

## Monitoring

**Alloy v1.22.1 and kube-state-metrics v2.21.0**, both pinned by digest, both with `linux/arm64` images.
`platform/monitoring/app/` sends cluster metrics and pod logs to a VictoriaMetrics (or any Prometheus remote-write
endpoint) and a Loki that already run outside the cluster. Every series and stream carries `cluster="k3s"`.
Argo CD syncs it through `platform/monitoring/application.yaml`.

| Piece | How |
|---|---|
| Container CPU, memory, network | cAdvisor on each kubelet, `https://<node-ip>:10250/metrics/cadvisor`, with Alloy's ServiceAccount token. RBAC: `nodes/metrics` only (the kubelet uses Webhook authorization in k3s; `nodes/proxy` would also allow exec) |
| Pod state, restarts, requests/limits | kube-state-metrics upstream `examples/standard`, moved into `monitoring` |
| Pod logs | `loki.source.kubernetes`: tails through the API, so no hostPath, no root, one replica for the whole cluster |
| Backends | Alloy writes to `victoriametrics.monitoring.svc:8428` and `loki.monitoring.svc:3100`: selectorless Services with a hand-written EndpointSlice (`platform/monitoring/endpoints.example.yaml`), so the real address lives in the overlay |
| Series budget | Only the metric families the dashboard uses are kept; cAdvisor's host cgroups and `id`/`name`/`image` labels are dropped |
| Dashboard | `platform/monitoring/dashboards/k3s.json`: datasource variables, so it imports into any Grafana |

Run and verified 2026-12-15 (steps 1–4 and the step 5 queries): Synced/Healthy about 2 min after the apply, no warnings
in Alloy's log, 212 series (84 cAdvisor, 128 kube-state-metrics) and log streams for every namespace. Alloy used
68 MiB and kube-state-metrics 16 MiB; the node's available memory dropped by about 130 MiB.

Notes from the run:
- Pods reached the backends on the node's VPN address, which Docker publishes; the curl check returned 200 from the
  metrics backend.
- The kubelet's serving certificate validated against the ServiceAccount `ca.crt`: no `insecure_skip_verify`.
- Loki's `/ready` returned 503 once in step 2, then 200 a minute later with its query API answering. A transient
  not-ready state, not a network problem: an HTTP status means the connection worked (`000` would not).
- Loki adds `service_name` (from the container) and `detected_level` on its own; Alloy only sends `cluster`,
  `namespace`, `pod`, `container`.

Sources: Alloy `v1.22.1` component reference (`discovery.kubernetes`, `prometheus.scrape`, `loki.source.kubernetes`,
`loki.write`), kube-state-metrics `v2.21.0` `examples/standard`, Kubernetes docs `kubelet-authn-authz`, k3s source at
`v1.37.3+k3s1` (`pkg/daemons/agent/agent.go`, `pkg/daemons/control/server.go`).

### 1. Backend Services (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
free -m                                               # on the node: baseline "available"
kubectl create namespace monitoring
kubectl apply -f <overlay>/platform/monitoring/endpoints.yaml    # your copy of endpoints.example.yaml
kubectl -n monitoring get svc,endpointslices
```

### 2. Check pods reach the backends (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n monitoring run nettest --rm -i --restart=Never \
  --image=curlimages/curl:8.24.0@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c -- \
  sh -c 'curl -s -m 5 -o /dev/null -w "vm %{http_code}\n" http://victoriametrics:8428/health;
         curl -s -m 5 -o /dev/null -w "loki %{http_code}\n" http://loki:3100/ready'
```

Both must print 200. A `000` means the pod can't reach the address: check the backend listens on it and that
the node's firewall lets the pod CIDR in. Don't go on until this passes.

### 3. Application (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl apply -f platform/monitoring/application.yaml
kubectl -n argocd get applications                    # monitoring  Synced  Healthy
kubectl -n monitoring get pods                        # alloy, kube-state-metrics 1/1 Running
```

### 4. Check Alloy (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n monitoring logs deploy/alloy | grep -iE 'level=(warn|error)' | head   # nothing about x509, 401/403 or remote write
kubectl -n monitoring port-forward deploy/alloy 12345   # http://localhost:12345: every component healthy
```

An `x509: certificate signed by unknown authority` on the `cadvisor` scrape means the kubelet's certificate doesn't
chain to the ServiceAccount CA. Then set `insecure_skip_verify = true` in its `tls_config` (with a comment why) and
push.

### 5. Data and dashboard

In Grafana Explore:
- metrics: `count({cluster="k3s"})` > 0, and `sum by (namespace) (container_memory_working_set_bytes{cluster="k3s", container!=""})`
  lists every namespace;
- logs: `{cluster="k3s", namespace="argocd"}` returns lines.

Provision `platform/monitoring/dashboards/k3s.json` the way your Grafana loads dashboards, open it, and pick the
metrics and logs datasources at the top. Then on the node: `free -m` against the baseline.

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl delete -f platform/monitoring/application.yaml     # no resources finalizer: a non-cascade delete, resources stay
kubectl delete namespace monitoring
kubectl delete clusterrole,clusterrolebinding alloy kube-state-metrics
```

## Sealed Secrets

**Sealed Secrets v0.41.2**, the upstream `controller.yaml` from the release, with the image pinned by digest
(`linux/arm64` included). The controller runs in `kube-system`, where `kubeseal` looks by default. Argo CD syncs it
through `platform/sealed-secrets/application.yaml`. Argo CD v3.6.6 ships a health check for `SealedSecret`.

Key renewal is off (`--key-renew-period=0`). Renewal adds a new key every 30 days, but it never re-encrypts the
SealedSecrets already in git, and each new key needs a fresh backup or a restore can't open what was sealed after
the last one. With one key, one backup stays valid. Rotating means re-sealing on purpose.

Run and verified 2026-12-20: every check below passed. The controller made exactly one key, and the backup's
certificate fingerprint matched `kubeseal --fetch-cert`. Together with MariaDB, the node's available memory dropped
by about 195 MiB.

Notes from the run:
- `kubectl` needs `KUBECONFIG` (Cluster install, step 5) in every new shell. Without it, it falls back to
  `localhost:8080` and the apply fails with `failed to download openapi … connection refused`. Every workstation
  block now starts with the export.
- The backup runs from the private overlay and the seal from this repo. In the wrong directory the redirect fails
  (`no such file or directory`) or `sops` finds no creation rules; either way nothing is written.

The private key exists only in the cluster. Lose the cluster without a backup and every secret must be re-created
and re-sealed. Back it up encrypted, somewhere off the node; this runbook uses SOPS with an age recipient.

Sources: sealed-secrets `v0.41.2` README ("How can I do a backup of my SealedSecrets?", key renewal) and
`cmd/controller` flags; Argo CD `v3.6.6` `resource_customizations/bitnami.com/SealedSecret`.

### 1. Install (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
free -m                                               # on the node: baseline "available"
kubeseal --version                                    # 0.41.2
kubectl apply -f platform/sealed-secrets/application.yaml
kubectl -n argocd get applications                    # sealed-secrets  Synced  Healthy
kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=300s
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key   # exactly one key
kubectl -n kube-system get deploy sealed-secrets-controller -o jsonpath='{.spec.template.spec.containers[0].args}{"\n"}'   # ["--key-renew-period=0"]
```

### 2. Back up the key (workstation)

The key goes straight from `kubectl` into `sops`; the plaintext never touches disk or the terminal. Run it from the
directory whose `.sops.yaml` names the age recipient, with `secrets/` under it (the private overlay, not this repo).

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
cd <overlay>
kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  | sops encrypt --filename-override secrets/sealed-secrets-key.sops.yaml --input-type yaml --output-type yaml /dev/stdin \
  > secrets/sealed-secrets-key.sops.yaml
```

Check that the backup holds the key the cluster uses: the two fingerprints must match.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
sops decrypt secrets/sealed-secrets-key.sops.yaml | yq -r '.items[0].data."tls.crt"' | base64 -d \
  | openssl x509 -noout -fingerprint -sha256
kubeseal --fetch-cert | openssl x509 -noout -fingerprint -sha256
```

Restore (README): apply the decrypted List before the controller starts, or apply it and then
`kubectl -n kube-system delete pod -l name=sealed-secrets-controller`.

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl delete -f platform/sealed-secrets/application.yaml   # non-cascade: resources stay
kubectl delete -k platform/sealed-secrets/app
```

Deleting the CRD deletes every SealedSecret and, through owner references, the Secrets they made. The key Secret
is not part of the manifests and stays.

## MariaDB

**MariaDB 10.11.20** (`mariadb:10.11.20`, pinned by digest, `linux/arm64/v8` included) as a one-replica StatefulSet in
`platform`, for every tenant to share: one database and one user per tenant. Argo CD syncs it through
`platform/mariadb/application.yaml`.

| Piece | How |
|---|---|
| Storage | `volumeClaimTemplates` on k3s's `local-path` class (`WaitForFirstConsumer`, a directory on the node). The PVC is `data-mariadb-0` |
| Name | Headless Service `mariadb`: `mariadb.platform.svc:3306` resolves to the pod IP |
| Root password | SealedSecret `mariadb-root` (key `password`), decrypted only by the controller. Sealed for one cluster; on another cluster, re-seal (step 1) |
| Probes | The image's `healthcheck.sh`: startup and readiness `--connect --innodb_initialized`, liveness `--connect` |
| Security | uid/gid 999 (the image's `mysql`), read-only rootfs with emptyDirs on `/run/mysqld` and `/tmp`, all capabilities dropped |
| Resources | request 50m / 256Mi, limit 512Mi; no custom `my.cnf` |

**Data loss:** `local-path` has `reclaimPolicy: Delete`. Deleting the pod or the StatefulSet keeps the data;
deleting the PVC or the `platform` namespace deletes it. Argo CD doesn't track PVCs made from
`volumeClaimTemplates`, so a prune doesn't remove them.

Checked on the workstation before the first run: the arm64 image as uid 999 with a read-only rootfs initialises,
passes `healthcheck.sh --connect --innodb_initialized`, and keeps a row across a restart. It logs an `io_uring` EPERM
warning (blocked by the container seccomp profile) and carries on.

Run and verified 2026-12-20: every check below passed. The Secret was decrypted from the SealedSecret within seconds,
the debug pod connected through the Service, the row and the PV name survived `kubectl delete pod mariadb-0`, and the
history grep for the live password returned 0.

Notes from the run:
- The first `dbtest` used `kubectl run --rm -i` and printed nothing: the client finished before `kubectl` attached.
  Its insert did run (two `kept` rows afterwards). The helper below runs detached and reads the logs instead.

Sources: `MariaDB/mariadb-docker` at the image's revision `611d3f9` (`10.11/docker-entrypoint.sh`,
`10.11/healthcheck.sh`), k3s `v1.37.3+k3s1` `manifests/local-storage.yaml`.

### 1. Seal the root password (workstation)

The password goes from `openssl` through `kubectl` into `kubeseal`; only the sealed form reaches disk. Run it from
this repo's root.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
cd <this repo>
openssl rand -base64 32 | tr -d '\n' \
  | kubectl create secret generic mariadb-root -n platform --from-file=password=/dev/stdin --dry-run=client -o yaml \
  | kubeseal --format yaml > platform/mariadb/app/sealedsecret.yaml
```

Add `sealedsecret.yaml` to `platform/mariadb/app/kustomization.yaml`, commit and push.

### 2. Application (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
free -m                                               # on the node: baseline "available"
kubectl apply -f platform/mariadb/application.yaml
kubectl -n argocd get applications                    # mariadb  Synced  Healthy
kubectl -n platform get sealedsecret,secret mariadb-root
kubectl -n platform rollout status statefulset/mariadb --timeout=300s
kubectl -n platform get pvc                           # data-mariadb-0  Bound  local-path
```

### 3. Connect from a debug pod (workstation)

The debug pod reads the password from the Secret itself, so it never appears in the terminal. It runs detached
and the output comes from its logs: with `kubectl run --rm -i`, the client can exit before `kubectl` attaches, and
the output is lost.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
IMG='mariadb:10.11.20@sha256:c337adf7a93246ddfda55015e45c8c7a0c7cb04674e4fcde7f8c471dd4f1cf71'
dbtest() {
  kubectl -n platform run dbtest --restart=Never --image="$IMG" --overrides="{\"spec\":{\"containers\":[{
    \"name\":\"dbtest\",\"image\":\"$IMG\",
    \"env\":[{\"name\":\"MYSQL_PWD\",\"valueFrom\":{\"secretKeyRef\":{\"name\":\"mariadb-root\",\"key\":\"password\"}}}],
    \"command\":[\"mariadb\",\"-h\",\"mariadb\",\"-uroot\",\"-e\",\"$1\"]}]}}" >/dev/null
  kubectl -n platform wait pod/dbtest --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null
  kubectl -n platform logs dbtest
  kubectl -n platform delete pod dbtest >/dev/null
}
dbtest "select version(); create database if not exists smoke; create table if not exists smoke.t (v varchar(10)); insert into smoke.t values ('kept'); select * from smoke.t"
```

The query goes inside JSON, so it can't contain double quotes. Expect `10.11.20-MariaDB-ubu2204` and one `kept` row.

### 4. Data survives a pod delete (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n platform get pvc data-mariadb-0 -o jsonpath='{.spec.volumeName}{"\n"}'   # note the PV name
kubectl -n platform delete pod mariadb-0
kubectl -n platform rollout status statefulset/mariadb --timeout=300s
kubectl -n platform get pvc data-mariadb-0 -o jsonpath='{.spec.volumeName}{"\n"}'   # the same PV name
dbtest "select * from smoke.t; drop database smoke"                                   # still one "kept" row
```

Then on the node: `free -m` against the baseline.

### 5. No plaintext in git (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
git log -p --all | grep -cF "$(kubectl -n platform get secret mariadb-root -o jsonpath='{.data.password}' | base64 -d)"   # 0
```

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl delete -f platform/mariadb/application.yaml   # non-cascade: resources stay
kubectl -n platform delete statefulset mariadb        # the PVC and its data stay
kubectl delete namespace platform                     # deletes the PVC: the data is gone
```

## Tenant chart

`chart/` (`tenant` 0.1.0, Helm **v4.3.3**, kubeconform **v0.8.0**) installed by hand for the demo tenant
`fleet/tenants/demo.yaml`: stock **Drupal 11.5.1** on PHP-FPM (`drupal:11.5.1-fpm`) behind a **Caddy 2.11.9**
sidecar (`caddy:2.11.9-alpine`), both pinned by digest with `linux/arm64/v8` included. One release per namespace
`tenant-<slug>`. The ApplicationSet takes over the install later.

| Piece | How |
|---|---|
| Pod | `app` (FPM on 9000) and `web` (Caddy on 8080, FastCGI to `127.0.0.1:9000`) |
| Webroot | An init container copies `/opt/drupal/web` from the app image into an emptyDir that Caddy serves |
| Files | PVC `demo-files` (`local-path`, `helm.sh/resource-policy: keep`): read-write in FPM, read-only in Caddy |
| Routing | Service `demo` port 80 → Caddy; Ingress `demo.example.com` on Traefik |
| Probes | FPM: tcp 9000. Caddy: readiness `GET /` through FPM (the installer redirect counts), liveness `/healthz` |
| Security | FPM: all capabilities dropped except CHOWN, DAC_OVERRIDE, FOWNER, KILL, SETGID, SETUID (a root master setuids its workers), no privilege escalation. Caddy: uid 1000, read-only rootfs, no capabilities |
| Resources | FPM request 50m / 128Mi, limit 1 CPU / 1Gi. Caddy request 10m / 32Mi, limit 128Mi |

Checked on the workstation before the first run: the same images, caps and mounts in Docker serve the Drupal
installer (`/core/install.php` 200), static files from Caddy and `/healthz`. A PVC mounted inside a **read-only**
webroot mount fails in runc (`make mountpoint …: read-only file system`), so the webroot mount in Caddy is
read-write. Without a database the site stays at the installer; that page is the check.

### 1. Lint and render (workstation)

```sh
helm lint chart/ -f fleet/tenants/demo.yaml
helm template demo chart/ -n tenant-demo -f fleet/tenants/demo.yaml \
  | kubeconform -strict -summary -kubernetes-version 1.37.0       # Valid: 5, Invalid: 0
```

### 2. Install (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
free -m                                                           # on the node: baseline "available"
helm install demo chart/ -n tenant-demo --create-namespace -f fleet/tenants/demo.yaml
kubectl -n tenant-demo rollout status deploy/demo --timeout=600s   # the first pull takes a few minutes
kubectl -n tenant-demo get pods,pvc,svc,ingress                   # 2/2 Running; demo-files Bound
```

### 3. Through the Ingress (node)

```sh
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: demo.example.com' http://127.0.0.1:30080/                  # 302
curl -s -H 'Host: demo.example.com' http://127.0.0.1:30080/core/install.php | grep -o '<title>[^<]*'          # <title>Choose language | Drupal
curl -s -o /dev/null -w '%{http_code}\n' -H 'Host: demo.example.com' http://127.0.0.1:30080/core/misc/drupal.js # 200
```

Then `free -m` against the baseline.

First run (2026-12-21): lint clean, kubeconform `Valid: 5`, pod 2/2 Running 81 s after the install (cold pulls),
all three curls as expected. The tenant took about 110 MiB of available memory (4262 → 4153 MiB).

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm uninstall demo -n tenant-demo            # the PVC stays (resource-policy keep)
kubectl delete namespace tenant-demo          # deletes the PVC: the files are gone
```

## Lifecycle Jobs

Chart `tenant` 0.2.0 runs the tenant's lifecycle without manual steps. The demo tenant installs stock Drupal
(minimal profile) into its own database on the shared MariaDB.

| Step | Where | When | Demo command |
|---|---|---|---|
| Database and user | Hook Job `<release>-database` in `platform` (weight -10) | pre-install, pre-upgrade | Idempotent SQL as root: `CREATE … IF NOT EXISTS`, `ALTER USER` sets the password from the Secret |
| Site install | Init container `install` in the Deployment | Every pod start, before `app` and `web` | `lifecycle.php install`: install an empty database, skip an installed one, refuse anything else |
| Deploy | Hook Job `<release>-deploy` in the tenant namespace (weight 0), the new app image | pre-upgrade | `lifecycle.php deploy`: rebuild caches if installed, else nothing |

Why the install is an init container and not a hook:

- **No traffic to a half-installed site.** Init containers finish before the app and web containers start, so
  no probe or request can boot a half-installed site. Such a request caches routes and fields mid-install, and
  those caches outlive the install.
- **It has the volumes.** A pre-install hook runs before the release's PVCs exist.
- **It works the same under Argo CD.** Argo CD renders the chart with `helm template` and maps `pre-install` and
  `pre-upgrade` to PreSync. It runs them on every sync, because it can't tell an install from an upgrade.
  Every step therefore checks its own state first. A failing PreSync Job stops the sync before the Deployment is
  applied (Argo CD docs, stable; the v3.6.6 pages are not published).

Hook Jobs run once (`backoffLimit: 0`). A succeeded Job is deleted, and a failed one stays for its logs. Hooks
start before the release's own ConfigMap is created or updated, so hooks with `useApp` mount a hook copy,
`<release>-hook-files`. Helm leaves that copy behind on uninstall.

| Failure | Effect |
|---|---|
| Database Job | `helm install`/`upgrade` fails; nothing else is applied |
| Install container | The pod stays in `Init:Error`/`Init:CrashLoopBackOff`; Service has no endpoint |
| Deploy Job | `helm upgrade` fails; the Deployment keeps the old image. No automatic rollback of the database |

"Installed" means `core.extension` is in the `config` table. A table count is not enough. Any bootstrap of an empty
database leaves tables behind: `dr cache:rebuild` on an empty database created `menu_tree`.

Checked on the workstation (Docker, the same images and caps, 2026-12-21):

- **Install:** an empty database installs in about 1 s, and a rerun prints `already installed`. A database with
  one stray table is refused. The front page returns 200 with `Log in | Demo tenant`.
- **Deploy:** on an empty database it does nothing. On an installed site it rebuilds caches.
- **Database Job:** runs twice with exit 0 (uid 999, read-only root fs, no caps), and the new user logs in.
- **Read-only settings.php:** the installer accepts it, but only when the config sync directory already exists,
  the database settings are valid and `hash_salt` is set. That is why the demo mounts an emptyDir at
  `/opt/drupal/config/sync`.

### 1. Seal the demo secrets (workstation)

`DB_PASSWORD` goes into two Secrets: `tenant-env` for the site and `db-demo` for the database Job, which runs next
to the MariaDB root Secret. The values go straight from `openssl` into `kubeseal`; only the sealed form reaches disk.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
mkdir -p secrets/tenants secrets/platform
DB_PW="$(openssl rand -hex 24)"
printf 'DB_PASSWORD=%s\nDRUPAL_HASH_SALT=%s\n' "$DB_PW" "$(openssl rand -hex 32)" \
  | kubectl create secret generic tenant-env -n tenant-demo \
      --from-env-file=/dev/stdin --dry-run=client -o yaml \
  | kubeseal --format yaml > secrets/tenants/demo-env.sealedsecret.yaml
printf '%s' "$DB_PW" \
  | kubectl create secret generic db-demo -n platform \
      --from-file=password=/dev/stdin --dry-run=client -o yaml \
  | kubeseal --format yaml > secrets/platform/db-demo.sealedsecret.yaml
unset DB_PW
kubectl apply -f secrets/tenants/demo-env.sealedsecret.yaml
kubectl apply -f secrets/platform/db-demo.sealedsecret.yaml
kubectl -n tenant-demo get secret tenant-env   # appears within seconds
kubectl -n platform get secret db-demo
```

Commit both sealed files.

### 2. Upgrade the demo to 0.2.0 (workstation)

The upgrade runs the path Argo CD takes on a first sync. The database Job creates the database. The deploy Job
finds no site and does nothing. Then the new pod's install container installs the site.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm upgrade demo chart/ -n tenant-demo -f fleet/tenants/demo.yaml   # returns after both hook Jobs succeed
kubectl -n tenant-demo get events --field-selector involvedObject.kind=Job   # demo-deploy: Completed
kubectl -n platform get events --field-selector involvedObject.kind=Job      # demo-database: Completed
kubectl -n tenant-demo rollout status deploy/demo --timeout=600s
kubectl -n tenant-demo logs deploy/demo -c install                   # install: done
```

### 3. Through the Ingress (node)

```sh
curl -s -H 'Host: demo.example.com' http://127.0.0.1:30080/ | grep -o '<title>[^<]*'   # <title>Log in | Demo tenant
```

### 4. Upgrade again and restart (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm upgrade demo chart/ -n tenant-demo -f fleet/tenants/demo.yaml
kubectl -n tenant-demo rollout restart deploy/demo
kubectl -n tenant-demo rollout status deploy/demo --timeout=300s
kubectl -n tenant-demo logs deploy/demo -c install                   # install: already installed
```

The second upgrade's deploy Job finds the site and rebuilds caches. The restart shows the install container
skipping an installed site.

First run (2026-12-21), with every check as expected:

- **First upgrade:** both hook Jobs completed in about 5 s each, and the install container printed `install: done`.
- **Node:** the curl showed `Log in | Demo tenant`.
- **Second upgrade and restart:** the deploy Job completed, and the install container printed `already installed`.

The private overlay's tenant then found a rolling-update gap. One restart, with a probe every second through the
Ingress, saw one 502 in 342 probes. The old pod's containers stopped on SIGTERM while Traefik still routed to it.
Both containers now sleep 5 s in `preStop` (`app.lifecycle`, `webServer.lifecycle`). The next restart had 0
failures in 50 probes.

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm rollback demo 1 -n tenant-demo           # back to chart 0.1.0 (the installer page); the database stays
kubectl -n platform exec mariadb-0 -- sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb -uroot -e "DROP DATABASE IF EXISTS demo; DROP USER IF EXISTS demo"'
```

## CronJobs

Chart `tenant` 0.3.0 adds `cronJobs`. They replace what a compose host does with cron entries or systemd timers.

| CronJob | Schedule (UTC) | What |
|---|---|---|
| `demo-cron` | Every 15 min | The app image as www-data: `lifecycle.php cron` runs the site's cron |
| `demo-db-dump` | 03:00 | The MariaDB image with the tenant's own database user: a gzipped dump on the PVC `demo-backups`, newest 7 kept |

- **A tick can hit an install.** The CronJobs exist as soon as the Deployment does, while the install container still
  runs. `core.extension` is already in the database then, so the cron command waits for the installer's own
  `install_task = done`.
- **No overlap.** `concurrencyPolicy: Forbid` skips a tick while the previous run is still going.
- **Missed runs.** `startingDeadlineSeconds` is not set, so after downtime the controller starts one Job for the
  latest missed run.
- **Time zone.** `timeZone` is always set. Without it, the schedule follows the controller manager's local time.
- **A dump counts only when complete.** The job writes to a temporary file, checks for the `Dump completed` line and
  then renames it.
- **The app never sees the dumps.** `backups` has no `mountPath`, so only the dump job mounts it.

This is not a real backup. The dumps are on the same disk as the database, and deleting the namespace deletes them.

Checked on the workstation (Docker, the rendered manifests' images, users and caps, 2026-12-22):

- **Cron:** skipped an empty database and an unfinished install, and ran on an installed site.
- **Dump:** restored into a scratch database, all 25 tables had the same `CHECKSUM TABLE` result.
- **Retention:** with 9 older files present, 7 were left, including the new one.
- **Wrong password:** exit 2, and no file left behind.

### 1. Upgrade the demo to 0.3.0 (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm upgrade demo chart/ -n tenant-demo -f fleet/tenants/demo.yaml
kubectl -n tenant-demo rollout status deploy/demo --timeout=300s
kubectl -n tenant-demo get cronjobs                       # demo-cron and demo-db-dump, SUSPEND False
```

### 2. Run both now (workstation)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n tenant-demo create job demo-cron-manual --from=cronjob/demo-cron
kubectl -n tenant-demo create job demo-db-dump-manual --from=cronjob/demo-db-dump
kubectl -n tenant-demo wait --for=condition=complete --timeout=300s \
  job/demo-cron-manual job/demo-db-dump-manual
kubectl -n tenant-demo logs job/demo-cron-manual          # cron: done
kubectl -n tenant-demo logs job/demo-db-dump-manual       # db-dump: /backups/demo-<time>.sql.gz (<n> bytes)
kubectl -n tenant-demo get pvc demo-backups               # Bound
```

Run the dump Job the same way before an upgrade that changes the database. Nothing does it automatically. Give each
manual Job a new name, or delete the old one first.

### 3. Scheduled runs (workstation, 15 minutes later)

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n tenant-demo get jobs                           # demo-cron-<number>: Complete
```

### 4. Restore drill (workstation)

A short-lived pod reads the newest dump from the PVC. The restore goes into a scratch database.

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
kubectl -n tenant-demo apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: dump-reader
spec:
  automountServiceAccountToken: false
  securityContext: {runAsUser: 999, runAsNonRoot: true}
  containers:
    - name: reader
      image: mariadb:10.11.20@sha256:c337adf7a93246ddfda55015e45c8c7a0c7cb04674e4fcde7f8c471dd4f1cf71
      command: [sleep, "3600"]
      volumeMounts:
        - {name: backups, mountPath: /backups, readOnly: true}
  volumes:
    - name: backups
      persistentVolumeClaim: {claimName: demo-backups}
YAML
kubectl -n tenant-demo wait --for=condition=ready pod/dump-reader --timeout=60s
kubectl -n tenant-demo exec dump-reader -- ls -l /backups
root() { kubectl -n platform exec -i mariadb-0 -- sh -c "MYSQL_PWD=\"\$MARIADB_ROOT_PASSWORD\" mariadb -uroot $1"; }
echo 'CREATE DATABASE demo_restore' | root
kubectl -n tenant-demo exec dump-reader -- sh -c 'zcat "$(ls -1 /backups/*.sql.gz | tail -n 1)"' | root demo_restore
echo 'SHOW TABLES' | root demo_restore | wc -l
echo 'SHOW TABLES' | root demo | wc -l                    # the same number, unless the site added a table since
echo 'DROP DATABASE demo_restore' | root
kubectl -n tenant-demo delete pod dump-reader
```

First run (2026-12-22):

- **Manual Jobs:** cron took 4 s, and the dump took 8 s (169,546 bytes).
- **Schedule:** the first scheduled `demo-cron` run completed in 4 s.
- **Restore drill:** the dump imported without errors, with 34 tables, the same number as the live database.

### Rollback

```sh
export KUBECONFIG=~/.kube/k3s-homelab.yaml
helm history demo -n tenant-demo                          # find the last revision on tenant-0.2.0
helm rollback demo <revision> -n tenant-demo              # removes the CronJobs; the PVC demo-backups stays
```
