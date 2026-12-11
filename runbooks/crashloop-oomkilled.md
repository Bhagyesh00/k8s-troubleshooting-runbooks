# Runbook: CrashLoopBackOff caused by OOMKilled

## Symptoms
- `kubectl get pods` shows `CrashLoopBackOff` or `OOMKilled`, and the RESTARTS count keeps going up.
- The pod is never Ready, or it flips between Running and a failed state.
- Alert examples: "pod restarting too often", "container OOMKilled".

## Checks (run in this order)
```bash
# 1. Status and restart count
kubectl get pods -n <namespace> -o wide

# 2. Last State, Reason, Exit Code and the memory limit
kubectl describe pod <pod> -n <namespace>

# 3. Only the reason of the last termination
kubectl get pod <pod> -n <namespace> \
  -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason}{"\n"}'

# 4. Logs of the previous run (may be empty or unavailable, see the note below)
kubectl logs <pod> -n <namespace> --previous

# 5. Events, newest last
kubectl get events -n <namespace> --sort-by=.lastTimestamp

# 6. Live usage, if metrics-server is installed
kubectl top pod <pod> -n <namespace> --containers
```

Reading the result:
- `Reason: OOMKilled` and `Exit Code: 137` mean the container was killed by the kernel because it went over its memory limit (137 = 128 + signal 9).
- If the Reason is `Error` and the exit code is not 137, this is not an OOM kill. Read the logs instead.
- A pod can also be evicted by the kubelet when the node is short of memory. That shows as `Evicted` in the status, not as OOMKilled.

## Cause
- The container used more memory than `resources.limits.memory`. The kernel OOM killer ended the process, the kubelet restarted it, and it was killed again. The kubelet waits longer after each failure (10 s, 20 s, 40 s, up to 5 min), which is what `CrashLoopBackOff` means.
- Typical reasons: the limit is too low for the real workload, a memory leak, a large load at start (caches, JVM heap bigger than the limit), or a burst of traffic.

## Fix
1. Decide whether the limit is wrong or the application is wrong. Check `kubectl top` (or your metrics) over time. If usage is steady and just above the limit, raise the limit. If it grows without end, it is a leak and the fix is in the code.
2. Raise the limit. For a Deployment:
   ```bash
   kubectl set resources deployment/<name> -n <namespace> \
     --requests=memory=256Mi --limits=memory=512Mi
   ```
   A bare Pod does not take a new limit from `kubectl apply` or `kubectl edit`. In the lab, delete it and apply the corrected manifest. Since Kubernetes 1.35 you can also raise the limit in place with the resize subresource:
   ```bash
   kubectl patch pod <pod> -n <namespace> --subresource resize \
     --patch '{"spec":{"containers":[{"name":"<container>","resources":{"limits":{"memory":"400Mi"}}}]}}'
   ```
3. Keep the request at a realistic typical value and the limit with headroom above the peak. For Java and similar runtimes, also set the heap (for example `-Xmx`) lower than the container limit.
4. Roll back if it gets worse:
   ```bash
   kubectl rollout undo deployment/<name> -n <namespace>
   ```

## Verify
```bash
kubectl get pod <pod> -n <namespace>          # READY 1/1, STATUS Running, RESTARTS no longer rising
kubectl rollout status deployment/<name> -n <namespace>
kubectl get pod <pod> -n <namespace> -o jsonpath='{.spec.containers[0].resources}{"\n"}'
```
Watch for a few minutes. A restart count that stays the same is the proof.

## Prevention
- Set requests and limits on every container. Review them from real usage, not by guessing.
- Alert on restarts: for example `increase(kube_pod_container_status_restarts_total[15m]) > 3`, and on `kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}`.
- Alert when memory usage is above about 85 percent of the limit for 10 minutes.
- Use a LimitRange and ResourceQuota per namespace so that every pod gets sane defaults.
- Load test before release, so the limit is based on the peak.

## Example output (from the lab)
Lab file: `lab/01-oomkilled.yaml` (a Python process allocates about 300 MB, the limit is 100Mi). Trimmed output from a local kind run (kind single node, Kubernetes v1.36.1).

```text
$ kubectl apply -f lab/01-oomkilled.yaml
pod/oom-demo created

$ kubectl get pod oom-demo -n lab -w
NAME       READY   STATUS             RESTARTS      AGE
oom-demo   0/1     OOMKilled          4 (98s ago)   2m22s
oom-demo   0/1     CrashLoopBackOff   4 (90s ago)   3m12s
oom-demo   1/1     Running            5 (90s ago)   3m12s
oom-demo   0/1     OOMKilled          5 (91s ago)   3m13s
```

The pod briefly shows Running each time the container starts, before the kernel kills it.

```text
$ kubectl describe pod oom-demo -n lab
...
    State:          Terminated
      Reason:       OOMKilled
      Exit Code:    137
      Started:      Mon, 07 Dec 2026 11:05:03 +0530
      Finished:     Mon, 07 Dec 2026 11:05:04 +0530
    Last State:     Terminated
      Reason:       OOMKilled
      Exit Code:    137
      Started:      Mon, 07 Dec 2026 11:04:38 +0530
      Finished:     Mon, 07 Dec 2026 11:04:39 +0530
    Ready:          False
    Restart Count:  3
    Limits:
      memory:  100Mi
    Requests:
      memory:     50Mi
...
Events:
  Normal   Pulled   ...  Successfully pulled image "python:3.13-alpine" ...
  Normal   Started  45s (x4 over 89s)  kubelet  Container started
  Warning  BackOff  44s (x3 over 84s)  kubelet  Back-off restarting failed container allocator in pod oom-demo_lab(...)
```

Note on logs: in this run `kubectl logs --previous` answered `unable to retrieve container logs for containerd://...`. Try again while the Pod is in `CrashLoopBackOff`, or use `kubectl logs` without `--previous`. The describe output is the reliable source for an OOM kill.

`kubectl top` needs metrics-server, which kind does not install:

```text
$ kubectl top pod -n lab
error: Metrics API not available
```

Fix applied in the lab (limit raised to 400Mi, pod recreated from the corrected file):

```text
$ kubectl delete pod oom-demo -n lab
$ sed 's/memory: "100Mi" .*/memory: "400Mi"/' lab/01-oomkilled.yaml | kubectl apply -f -
pod/oom-demo created
$ kubectl get pod oom-demo -n lab
NAME       READY   STATUS    RESTARTS   AGE
oom-demo   1/1     Running   0          25s
$ kubectl logs oom-demo -n lab
allocating 300 MB
done
```

Applying a changed limit to the running Pod (a normal update, not the resize subresource) is rejected by the API server:

```text
The Pod "oom-demo" is invalid: spec: Forbidden: pod updates may not change fields other than `spec.containers[*].image`, ...
```
