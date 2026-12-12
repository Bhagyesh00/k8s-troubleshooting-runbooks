# k8s-troubleshooting-runbooks

Demo / learning project. Runbooks, scripts and a "break it" lab for common Kubernetes problems. It contains no company code or data.

## Runbooks

- [CrashLoopBackOff caused by OOMKilled](runbooks/crashloop-oomkilled.md)
- [502 or 503 from the ingress](runbooks/ingress-502.md)
- [TLS certificate expiry](runbooks/tls-cert-expiry.md)
- [Node disk full (DiskPressure)](runbooks/node-disk-full.md)
- [Template for new runbooks](runbooks/TEMPLATE.md)

Each runbook has: symptoms, checks with real commands, cause, fix, verify, prevention, and example output from a local kind run.

## Break it lab (kind)

Needs: Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm.

```bash
kind create cluster --name lab --config lab/kind-config.yaml
kubectl create namespace lab
kubectl apply -f lab/01-oomkilled.yaml
kubectl get pod oom-demo -n lab -w     # watch it go to OOMKilled and CrashLoopBackOff
```

Then follow [runbooks/crashloop-oomkilled.md](runbooks/crashloop-oomkilled.md) to find the cause and fix it.

| Lab file | What is broken | Result |
|----------|----------------|--------|
| `lab/01-oomkilled.yaml` | memory limit (100Mi) lower than what the process allocates (about 300 MB) | `OOMKilled`, then `CrashLoopBackOff` |
| `lab/02-bad-readiness.yaml` | readiness probe path does not exist | pods never Ready, ingress answers 503 |
| `lab/03-wrong-service-port.yaml` | Service `targetPort` 9090, container listens on 8080 | ingress answers 502 |

### Ingress for labs 02 and 03 (Traefik)

```bash
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm install traefik traefik/traefik --version 43.2.0 --namespace traefik --create-namespace \
  --set service.spec.type=ClusterIP --wait

kubectl port-forward -n traefik svc/traefik 28080:80 &     # leave it running, or use a second terminal
kubectl apply -f lab/02-bad-readiness.yaml
curl -s -i -H "Host: web.localtest.me" http://127.0.0.1:28080/   # 503 no available server
```

Delete lab 02 or just apply lab 03 over it (`kubectl apply -f lab/03-wrong-service-port.yaml`). The request then returns 502. The runbook [ingress-502.md](runbooks/ingress-502.md) explains the difference and the fix. `web.localtest.me` resolves to 127.0.0.1, and the `Host` header is what Traefik routes on.

### TLS and disk labs

```bash
# 1-day self-signed certificate in a TLS Secret, then check it
openssl req -x509 -newkey rsa:2048 -nodes -keyout tls.key -out tls.crt -days 1 -subj "/CN=web.localtest.me"
kubectl create secret tls web-tls -n lab --cert=tls.crt --key=tls.key
./scripts/check-cert-expiry.sh -n lab

# disk report inside the kind node container
docker exec -i lab-control-plane bash -s < scripts/disk-report.sh
```

Git Bash on Windows turns arguments that start with `/` (such as `-subj "/CN=..."` or `/var/lib/...`) into Windows paths. Put `MSYS_NO_PATHCONV=1` in front of those commands, or use WSL.

Note: kind turns kubelet eviction and image garbage collection off, so a real DiskPressure cannot be produced on a kind node. The disk runbook explains the thresholds and shows the report from a healthy node.

### Clean up

```bash
kind delete cluster --name lab
```

## Scripts

- `scripts/pod-triage.sh` (and `pod-triage.ps1` for Windows PowerShell 5.1): pods that are not Running or not Ready, restarts, last state reason, and recent Warning events for a namespace
- `scripts/check-cert-expiry.sh`: days left on TLS certificates of hosts (openssl) and of `kubernetes.io/tls` Secrets (`-n NAMESPACE`). Warns under 30 days by default (`-d DAYS`) and exits with 1 if any certificate is expired or under the threshold
- `scripts/disk-report.sh`: file system and inode usage, biggest folders under `/var/lib`, container images (crictl), journal size and biggest logs on a node

```bash
./scripts/pod-triage.sh lab
powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/pod-triage.ps1 lab
./scripts/check-cert-expiry.sh -d 14 example.com
./scripts/check-cert-expiry.sh -n lab
./scripts/disk-report.sh -h
```

The shell scripts have a `-h` help text. For the PowerShell script use `Get-Help .\scripts\pod-triage.ps1 -Full`. `check-cert-expiry.sh` needs GNU `date` (Linux, WSL, Git Bash). CI runs shellcheck on the shell scripts (`.github/workflows/lint.yml`).

## What was tested

Local checks on a single-node kind cluster (Kubernetes v1.36.1, Traefik chart 43.2.0):

- shellcheck (stable) on `scripts/*.sh`: clean
- kubeconform (`-strict`) on the three lab manifests: valid
- Labs 01, 02, 03, TLS and disk: run on kind, output is in the runbooks
- `pod-triage.sh` and `pod-triage.ps1` (Windows PowerShell 5.1): identical output on the lab namespace
- `check-cert-expiry.sh`: on a 1-day, a 90-day and an expired Secret and on `example.com:443`
- actionlint on `.github/workflows/lint.yml`: clean

Not tested: a GitHub Actions run, a real DiskPressure eviction (see the note above), cert-manager renewal, other ingress controllers, and PowerShell 7.

## What I learned

- Traefik answers 503 when a Service has no ready endpoint, and 502 when endpoints exist but nothing listens on the `targetPort`. The 503 comes from the chart's `allowEmptyServices` setting; without it the answer is 404.
- Since Kubernetes 1.35 a Pod's memory limit can be raised in place with the `resize` subresource. A normal update of the limit is still rejected.
- Integer division can hide an expired certificate: one that expired an hour ago showed as "0 days left". The script now checks the end time against the current time first.
