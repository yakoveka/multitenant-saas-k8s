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
| `app.resources`, `app.securityContext`, `app.*Probe` | Passed through as written |
| `webServer.enabled` | Adds the `web` sidecar; the Service then targets it instead of the app |
| `webServer.config` | File name → content, mounted read-only at `webServer.configMountPath`. A change rolls the pod |
| `webroot.enabled` | An emptyDir shared by both containers |
| `webroot.copyFrom` | Optional. An init container copies this app-image directory into the webroot. Leave it empty when the app's entrypoint fills `webroot.appMountPath` itself |
| `persistence.<name>` | A PVC (`size`, `storageClass`), mounted at `mountPath` in the app and read-only at `webServerMountPath` in the sidecar. Kept on `helm uninstall` |
| `ingress.host`, `ingress.className` | Required host; `traefik` by default |
| `imagePullSecrets`, `podSecurityContext` | Pod level |
| `extraContainers`, `extraVolumes`, `*.extraVolumeMounts` | Extension points |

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
| A vhost in the proxy | `Ingress` |
| A per-tenant network | A per-tenant Namespace (NetworkPolicy comes later) |
