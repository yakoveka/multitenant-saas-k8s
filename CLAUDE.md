# multitenant-saas-k8s — agent instructions

Public repo. Everything committed here is published, so this file stays generic. Private context (where the
plan and task board live, the private overlay repo) is in the gitignored `CLAUDE.local.md`.

## Rules

- **Public by default.** Never commit hostnames, IPs, tenant names, secrets, registry paths of private images,
  or anything naming the private application or its internals. App-specific values, commands and Jobs belong
  in the private overlay. `scripts/leak-check.sh` runs as the pre-commit hook; never bypass it (`--no-verify`).
- **Generic chart.** App specifics enter only through values and extension points (extra containers, volumes,
  Job / CronJob hooks). Prove each feature on the stock demo app first.
- **Pin every version** (k3s, Argo CD, charts, images by tag and digest where possible). Claims about a tool's
  flags or behaviour come from the docs for the pinned version, never from memory; say "unverified" otherwise.
- **The cluster host is a shared homelab box.** Commands that change it are run by the maintainer; an agent
  prepares them (in `docs/runbook.md`) and asks before any read-only remote command.
- **KUBECONFIG first.** Start every `kubectl` or `kubeseal` block handed to the maintainer with
  `export KUBECONFIG=~/.kube/k3s-homelab.yaml`. Without it, `kubectl` falls back to `localhost:8080`.
- **Homelab/staging wording.** Docs never imply this is how a production system runs.

## Commands

| Command | What |
|---|---|
| `scripts/leak-check.sh` | Scan staged files (default) or `--all` tracked files |
| `helm lint chart/ -f fleet/tenants/demo.yaml` | Chart lint (helm v4.3.3, mise) |
| `helm template demo chart/ -f fleet/tenants/demo.yaml \| kubeconform -strict -summary -kubernetes-version 1.37.0` | Schema check of rendered manifests (kubeconform v0.8.0, mise) |

Hooks: `git config core.hooksPath .githooks` once per clone.
