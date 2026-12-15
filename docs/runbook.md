# Runbook

Commands that change the cluster host, in the order they were run. Each entry: date, pinned version, the
exact command, and how it was verified. Hostnames and addresses are placeholders (`<node>`, `<lan-cidr>`).

## Prerequisites (workstation)

- `kubectl`, `helm`, `kubeconform`; the secrets tool chosen in the plan (SOPS + age, or kubeseal).
- `git config core.hooksPath .githooks` and `git config leakcheck.patterns <path>` once per clone.

## Cluster install

_(not started)_
