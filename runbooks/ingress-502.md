# Runbook: 502 or 503 from the ingress

## Symptoms
- A request through the ingress returns `502 Bad Gateway` or `503 Service Unavailable`.
- Other hosts on the same ingress controller work. Only one app fails.
- The pods may look fine (Running), or they may be Running but not Ready (`0/1`).

What the status code means in the lab (Traefik):

| Code | Lab case | What happened |
|------|----------|---------------|
| 503 | Lab 2, bad readiness path | The Service has no ready endpoint. Traefik has no server to send to ("no available server"). |
| 502 | Lab 3, wrong Service targetPort | The Service has endpoints, but nothing listens on the target port. The connection is refused, so Traefik answers Bad Gateway. |
| 404 | Host not matched by any Ingress rule | Traefik does not know the host. |

Other controllers use other words for the same cases (for example NGINX Ingress answers 503 when there are no endpoints), so test the cause, not only the number.

## Checks (run in this order)
```bash
# 1. Reproduce through the controller (host header = the Ingress host)
curl -s -i -H "Host: <host>" http://<ingress-address>/

# 2. Pods: Running is not enough. Look at READY.
kubectl get pods -n <namespace> -o wide
kubectl get events -n <namespace> --sort-by=.lastTimestamp | grep -i -E "unhealthy|probe"

# 3. Does the Service select the pods, and are the endpoints ready?
kubectl get svc <service> -n <namespace> -o wide
kubectl get endpointslices -n <namespace> \
  -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'

# 4. Port chain: Ingress backend port -> Service port -> targetPort -> containerPort
kubectl get ingress <ingress> -n <namespace> -o yaml
kubectl get svc <service> -n <namespace> -o jsonpath='{.spec.ports[*]}{"\n"}'
kubectl get pod <pod> -n <namespace> -o jsonpath='{.spec.containers[*].ports}{"\n"}'

# 5. Test the pod directly and then the Service, from inside the cluster
kubectl run curl-test -n <namespace> --restart=Never --image=curlimages/curl:8.23.0 --command -- sleep 120
kubectl exec -n <namespace> curl-test -- curl -sS -m 5 -o /dev/null -w '%{http_code}\n' http://<pod-ip>:<container-port>/
kubectl exec -n <namespace> curl-test -- curl -sS -m 5 -o /dev/null -w '%{http_code}\n' http://<service>.<namespace>.svc.cluster.local/
kubectl delete pod curl-test -n <namespace> --now

# 6. Controller logs and which IngressClass is used
kubectl logs -n <controller-namespace> deploy/<controller> --tail=50
kubectl get ingressclass
```

Decision table:
- No endpoints, or `ready=false`: the readiness probe fails or the selector does not match. Go to "Fix A".
- Endpoints are ready, the pod answers on its own port, but the Service address is refused: the targetPort is wrong. Go to "Fix B".
- Endpoints are ready and the Service works inside the cluster, but the ingress still fails: check the Ingress backend port and the IngressClass, then the controller logs.
- 504 (timeout) is a slow or hanging backend. Check the app logs and the controller timeouts.

## Cause
- Lab 2: the readiness probe path (`/healthz-wrong`) returns 404, so both pods stay `0/1` Ready. Kubernetes keeps them out of the Service endpoints. The ingress has nothing to send traffic to: 503.
- Lab 3: the Service `targetPort` is 9090 but the container listens on 8080. The pods are Ready and the endpoints are listed (with port 9090), but every connection to them is refused: 502.

## Fix
A. Readiness problem
1. Find the real health path of the app and set it in the probe (or fix the app so that the path exists).
2. Apply and wait for the rollout:
   ```bash
   kubectl apply -f <fixed-manifest>.yaml
   kubectl rollout status deployment/<name> -n <namespace>
   ```
3. Do not remove the probe to "make it green". That sends traffic to pods that cannot serve it.

B. Wrong Service port
1. Set `targetPort` to the container port. Naming the container port and using the name (`targetPort: http`) avoids this drift.
   ```bash
   kubectl patch svc <service> -n <namespace> --type=json \
     -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
   ```
2. Roll back if needed: re-apply the previous manifest (`git revert` and apply), or `kubectl rollout undo deployment/<name> -n <namespace>` for Deployment changes.

## Verify
```bash
curl -s -o /dev/null -w "%{http_code}\n" -H "Host: <host>" http://<ingress-address>/   # 200
kubectl get pods -n <namespace>                                                         # READY 1/1
```
After a Service change the controller needs a moment to pick up the new endpoints. In the lab the first request after the patch still returned 502, and the next requests returned 200. Repeat the request a few times before you decide that the fix failed.

## Prevention
- Probe a path that the app really has, and test the probe in staging. Add a `startupProbe` for slow starters.
- Use named container ports and `targetPort: <name>`.
- Run `kubeconform` and a deploy smoke test (`curl` through the ingress) in CI.
- Alert on: Deployment with `availableReplicas` lower than `replicas`, Services with no ready endpoints, and the ratio of 5xx at the ingress controller.
- Use `kubectl rollout status` in the pipeline so a bad rollout fails the job.

## Example output (from the lab)
The lab uses Traefik, installed with Helm on a kind cluster. The Service stays `ClusterIP`, and the check goes through `kubectl port-forward`.

```bash
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm install traefik traefik/traefik --version 43.2.0 --namespace traefik --create-namespace \
  --set service.spec.type=ClusterIP --wait

kubectl create namespace lab
kubectl port-forward -n traefik svc/traefik 28080:80 &
```

The chart creates the IngressClass `traefik` (chart 43.1.0, Traefik v3.8.0 in this run).

### Lab 2: wrong readiness path (`lab/02-bad-readiness.yaml`)
```text
$ kubectl get pods -n lab
NAME                   READY   STATUS    RESTARTS   AGE
web-8454799cd4-2krf9   0/1     Running   0          40s
web-8454799cd4-8xvs9   0/1     Running   0          40s

$ kubectl get events -n lab --sort-by=.lastTimestamp | grep Unhealthy
Warning   Unhealthy   pod/web-8454799cd4-2krf9   Readiness probe failed: HTTP probe failed with statuscode: 404

$ kubectl get endpointslices -n lab -o jsonpath='{range .items[0].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'
10.244.0.9 ready=false
10.244.0.10 ready=false

$ curl -s -i -H "Host: web.localtest.me" http://127.0.0.1:28080/
HTTP/1.1 503 Service Unavailable
Content-Type: text/plain; charset=utf-8
Content-Length: 20

no available server

$ curl -s -o /dev/null -w "unknown host: %{http_code}\n" -H "Host: nope.localtest.me" http://127.0.0.1:28080/
unknown host: 404
```

Fix (probe path changed to `/`) and result:
```text
$ sed 's#path: /healthz-wrong#path: /#' lab/02-bad-readiness.yaml | kubectl apply -f -
deployment.apps/web configured
$ kubectl rollout status deploy/web -n lab
deployment "web" successfully rolled out
$ curl -s -o /dev/null -w "fixed: %{http_code}\n" -H "Host: web.localtest.me" http://127.0.0.1:28080/
fixed: 200
```

### Lab 3: wrong Service targetPort (`lab/03-wrong-service-port.yaml`)
```text
$ kubectl get pods -n lab
NAME                   READY   STATUS    RESTARTS   AGE
web-6874d569cd-46fv5   1/1     Running   0          10s
web-6874d569cd-zlhlt   1/1     Running   0          9s

$ kubectl get endpointslices -n lab -o jsonpath='{.items[0].ports[0].port}{" "}{range .items[0].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'
9090 10.244.0.11 ready=true
10.244.0.12 ready=true

$ curl -s -i -H "Host: web.localtest.me" http://127.0.0.1:28080/
HTTP/1.1 502 Bad Gateway
Content-Length: 11

Bad Gateway
```

Direct tests from a pod inside the cluster show where the break is:
```text
pod:8080 -> 200
curl: (7) Failed to connect to 10.244.0.11:9090 after 0 ms: Could not connect to server
curl: (7) Failed to connect to web.lab.svc.cluster.local:80 after 2 ms: Could not connect to server
```

Fix and result:
```text
$ kubectl patch svc web -n lab --type=json -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":"http"}]'
service/web patched
(for about a second after the patch, requests still got 502)
attempt 1: 200
attempt 2: 200
attempt 3: 200
```

Why 503 in lab 2 and 502 in lab 3: with no ready endpoint the controller has no backend at all, so it answers 503 itself. With a ready endpoint it does open a connection, the connection is refused, and the controller reports a bad gateway.

Traefik answers 503 in lab 2 because its Helm chart turns on `allowEmptyServices` for the Ingress provider. Without it, Traefik drops a route that has no endpoints and answers 404.
