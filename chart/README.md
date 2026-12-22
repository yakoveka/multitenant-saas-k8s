# tenant chart

One tenant of a multi-tenant PHP app: an app container (e.g. PHP-FPM), an optional web-server sidecar that serves
the webroot and talks FastCGI to the app, PVCs, a Service and an Ingress. One release per namespace; object names
are the release name. The demo tenant is `fleet/tenants/demo.yaml` (stock Drupal + Caddy).

```sh
helm lint chart/ -f fleet/tenants/demo.yaml
helm template demo chart/ -n tenant-demo -f fleet/tenants/demo.yaml | kubeconform -strict -summary
```

## Values

| Key | What |
|---|---|
| `app.image` | Required. `repository:tag@sha256:digest` |
| `app.port` | Container port, 9000 by default |
| `app.env`, `app.envFrom` | Plain env and Secret references (e.g. a decrypted SealedSecret) |
| `app.resources`, `app.securityContext`, `app.*Probe`, `app.lifecycle` | Passed through as written (also under `webServer`). A `preStop` sleep lets a terminating pod serve until the ingress drops its endpoint |
| `webServer.enabled` | Adds the `web` sidecar; the Service then targets it instead of the app |
| `webServer.config` | File name → content, mounted read-only at `webServer.configMountPath`. A change rolls the pod |
| `webroot.enabled` | An emptyDir shared by both containers |
| `webroot.copyFrom` | Optional. An init container copies this app-image directory into the webroot. Leave it empty when the app's entrypoint fills `webroot.appMountPath` itself |
| `app.configFiles.<file>` | `mountPath` + `content`: one read-only file in the app, the install container and `useApp` hooks and cron jobs (settings, lifecycle scripts). A change rolls the pod |
| `install` | `enabled`, `command`/`args`, `resources`. An init container with the app's image, env and mounts that installs the site before anything can reach it. Runs on every pod start, so it must skip an installed site |
| `hooks.<name>` | A Helm hook Job: `events`, `weight`, `namespace`, `image` or `useApp: true` (the app's image, env, pull secrets, securityContext and config files), `command`/`args`, `env`, `envFrom`, `resources`, `securityContext`, `activeDeadlineSeconds`. One attempt; a failed Job stays for its logs |
| `cronJobs.<name>` | A CronJob: `schedule`, `timeZone` (default `Etc/UTC`), `suspend`, `mounts` (persistence entry → path), `backoffLimit`, and the container fields of `hooks`. `useApp: true` also mounts every persistence entry with a `mountPath`. Runs never overlap. The command must skip a site that is still installing |
| `persistence.<name>` | A PVC (`size`, `storageClass`), mounted at `mountPath` in the app and read-only at `webServerMountPath` in the sidecar. Without a `mountPath`, only cron jobs that list it in `mounts` see it. Kept on `helm uninstall` |
| `ingress.host`, `ingress.className` | Required host; `traefik` by default |
| `imagePullSecrets`, `podSecurityContext` | Pod level |
| `extraContainers`, `extraVolumes`, `*.extraVolumeMounts` | Extension points |

## Lifecycle

```text
helm install / Argo CD sync
  ├─ hook  <release>-database   pre-install,pre-upgrade  weight -10  (e.g. in the database's namespace)
  ├─ hook  <release>-deploy     pre-upgrade              weight 0    (new app image: migrations, cache rebuild)
  ├─ Deployment
  │    └─ init: copy-webroot → install (skips an installed site) → app + web start → probes → Service
  └─ CronJobs  <release>-cron, <release>-db-dump  (on their schedule, from the moment they are created)
```

Argo CD runs `pre-install` and `pre-upgrade` hooks as PreSync on every sync, so each step checks its own state
first. Runbook: `docs/runbook.md`, "Lifecycle Jobs" and "CronJobs".

## From docker compose

How the fields of a per-tenant compose service map onto this chart:

| Compose | Here |
|---|---|
| The app service | `app` container in a one-replica Deployment |
| A shared reverse proxy serving the webroot through a bind mount | A `web` sidecar per pod; the webroot is an emptyDir |
| Named volumes / bind mounts for uploads | `persistence.*` PVCs |
| `mem_limit` (with `memswap_limit` equal to it) | `resources.limits.memory`; pods get no swap by default |
| `cpus` | `resources.limits.cpu` (the same CFS quota) |
| `cap_drop` / `cap_add` | `securityContext.capabilities` |
| `security_opt: no-new-privileges` | `allowPrivilegeEscalation: false` |
| `pids_limit` | No per-pod field: the kubelet's `podPidsLimit` is set per node |
| `env_file` | `envFrom` a Secret |
| `healthcheck` | `startupProbe` / `readinessProbe` / `livenessProbe`, which also gate traffic and restarts |
| A host cron entry or systemd timer | `cronJobs.*` |
| A vhost in the proxy | `Ingress` |
| A per-tenant network | A per-tenant Namespace (NetworkPolicy comes later) |
