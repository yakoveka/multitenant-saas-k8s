# multitenant-saas-k8s

Work in progress. A multi-tenant SaaS fleet on Kubernetes, built in public as a homelab project:

- single-node k3s on a Raspberry Pi first, then a small managed cluster provisioned with OpenTofu;
- one Namespace per tenant, isolated with NetworkPolicy;
- one Helm chart, with one tenant file per customer;
- Argo CD ApplicationSet over `fleet/tenants/*.yaml`;
- canary-first upgrades through `channels/`.

This is a **homelab/staging** setup. It is not how any production system runs. The demo workload is a stock
upstream app; the real application and its configuration live elsewhere, in a private overlay.

## Layout

| Path | What |
|---|---|
| `chart/` | The tenant Helm chart |
| `platform/` | Shared services: Argo CD (`argocd/`), a smoke-test Application (`hello/`), metrics and logs (`monitoring/`), Sealed Secrets (`sealed-secrets/`), the shared MariaDB (`mariadb/`) |
| `fleet/tenants/` | One file per tenant; the ApplicationSet reads these |
| `channels/` | Image tags per release channel (canary, stable) |
| `docs/` | Runbook and design notes |
| `scripts/leak-check.sh` | Fails the commit on private IPs, keys and private terms |

## License

MIT
