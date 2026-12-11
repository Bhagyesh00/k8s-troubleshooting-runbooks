# Runbook: node disk full (DiskPressure)

## Symptoms
- `kubectl describe node` shows the condition `DiskPressure=True`, and the node has the taint `node.kubernetes.io/disk-pressure:NoSchedule`. New pods are not scheduled on it.
- Pods are `Evicted` with the message "The node was low on resource: ephemeral-storage" (or "inodes").
- Image pulls fail (`no space left on device`), pods stay in `ContainerCreating` or `ImagePullBackOff`.
- The node itself shows `No space left on device` in logs or in SSH sessions. Databases or the container runtime stop.
- Alert examples: "NodeFilesystemSpaceFillingUp" (node-exporter), "KubeNodePressure" and "KubeNodeEviction" (kubernetes-mixin).

## Checks (run in this order)
```bash
# 1. Which node, and what does the kubelet say?
kubectl get nodes
kubectl describe node <node> | sed -n '/^Conditions:/,/^Addresses:/p'
kubectl describe node <node> | grep -i -E "taints|disk|evict"

# 2. Which pods were evicted on it?
kubectl get pods -A --field-selector=status.phase=Failed | grep -i evicted
kubectl get events -A --field-selector reason=Evicted --sort-by=.lastTimestamp | tail

# 3. On the node: what is using the space? (script from this repo, run as root)
ssh <node> 'sudo bash -s' < scripts/disk-report.sh
# kind lab node:
docker exec -i lab-control-plane bash -s < scripts/disk-report.sh

# 4. The manual version of the same steps
df -h; df -i
sudo du -xh --max-depth=2 /var/lib | sort -rh | head
sudo crictl images | head
sudo journalctl --disk-usage
sudo find /var/log -xdev -type f -printf '%s\t%p\n' | sort -rn | head
```

Where space usually goes:
1. Container images and layers (`/var/lib/containerd` or `/var/lib/docker`): many old image versions.
2. Container logs (`/var/log/pods`, `/var/log/containers`): a chatty pod with no log rotation.
3. Writable layers and `emptyDir` volumes of pods (`/var/lib/kubelet/pods`): an app that writes big temp files.
4. The systemd journal and other OS logs.
5. Inodes: `df -i` at 100 percent with free space left means too many small files.

## Cause
- The node file system went over the kubelet eviction threshold, so the kubelet marks `DiskPressure`, stops new pods, tries to free space by deleting unused images and dead containers, and then evicts pods.
- The disk report tells which of the five areas above is the cause.

### How the kubelet decides
- Hard eviction thresholds. Defaults on a normal (non-kind) Linux kubelet: `memory.available<100Mi`, `nodefs.available<10%`, `nodefs.inodesFree<5%`, `imagefs.available<15%`, `imagefs.inodesFree<5%`. When a signal crosses its threshold, the node gets the pressure condition. The kubelet first deletes unused images and dead containers, then evicts pods.
- `nodefs` is the file system for the kubelet root, `/var/lib/kubelet` (volumes, logs). `imagefs` is the optional separate file system that the container runtime uses for images and writable layers. If there is no separate imagefs, both are the same disk.
- Image garbage collection runs before eviction. When disk use is above `imageGCHighThresholdPercent` (default 85), the kubelet deletes unused images, oldest first, until the use is below `imageGCLowThresholdPercent` (default 80). An image is only removed if it is older than `imageMinimumGCAge` (default 2 minutes) and no container uses it.
- Dead containers are also cleaned up. Pod logs are rotated by the kubelet at `containerLogMaxSize` (default 10Mi) and `containerLogMaxFiles` (default 5).
- When the kubelet must evict, it ranks pods by whether their usage is above their requests, then by priority, then by usage. It does not remove running images that pods use.
- The node condition stays true for `evictionPressureTransitionPeriod` (default 5 minutes) after the signal clears.

## Fix
1. Find the biggest consumer with the disk report. Do not delete in `/var/lib/containerd` or `/var/lib/kubelet` by hand.
2. Free space in the safe way for that area:
   - Images: `sudo crictl rmi --prune` (removes images not used by any container).
   - Logs: truncate a runaway container log only if you must (`sudo truncate -s 0 <file>`), then fix the noisy pod. Shrink the journal with `sudo journalctl --vacuum-size=200M`.
   - Evicted pods: `kubectl delete pods -A --field-selector=status.phase=Failed` removes the leftover Failed pods (check the list first).
   - A pod that writes big files: set `resources.limits.ephemeral-storage` and fix the app (see Prevention).
3. If the node is still full, cordon and drain it, then replace it (cloud node pools) or enlarge the disk. Draining: `kubectl cordon <node>` then `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`.
4. Roll back: freeing space is not reversible, so look before you delete and prefer the prune commands above. `kubectl uncordon <node>` returns a drained node to service.

## Verify
```bash
kubectl describe node <node> | grep -i -E "DiskPressure|Taints"   # DiskPressure False, no disk-pressure taint
ssh <node> 'df -h /var'                                            # below the eviction threshold with margin
kubectl get pods -A -o wide | grep <node>                          # pods are Running again
```
Allow a few minutes: the kubelet keeps the condition for the transition period after the disk recovers.

## Prevention
- Alert at 75 to 80 percent disk use and on predicted fill (`predict_linear` on `node_filesystem_avail_bytes`), well before the 85 percent image GC and 90 percent eviction levels.
- Give the container runtime and the logs enough disk, and put `/var/lib/containerd` on its own volume if you can.
- Set `resources.requests/limits.ephemeral-storage` on pods that write to disk, and size-limit `emptyDir` volumes (`sizeLimit`).
- Keep log rotation on (`containerLogMaxSize`, `containerLogMaxFiles`) and ship logs off the node.
- Delete old image tags in your pipeline and avoid `latest`-style churn that fills the node with layers.
- Limit the journal size (`SystemMaxUse=` in `journald.conf`).

## Example output (from the lab)
Test environment: a single-node kind cluster, node container `lab-control-plane`. The lab disk is the Docker Desktop disk (about 1 TB, 17 percent used), so a real DiskPressure could not be reproduced here, and the output below is from the healthy node. It shows what the report prints and where to read it.

Node conditions:
```text
$ kubectl describe node lab-control-plane
Conditions:
  Type             Status  ...  Reason                       Message
  MemoryPressure   False   ...  KubeletHasSufficientMemory   kubelet has sufficient memory available
  DiskPressure     False   ...  KubeletHasNoDiskPressure     kubelet has no disk pressure
  PIDPressure      False   ...  KubeletHasSufficientPID      kubelet has sufficient PID available
  Ready            True    ...  KubeletReady                 kubelet is posting ready status
```

kind turns the eviction and image GC off, so a kind node never evicts for disk. This is the kubelet config of the lab node, not a production value:
```text
$ docker exec lab-control-plane grep -n -i -E "evict|imageGC|imageMinimumGCAge" /var/lib/kubelet/config.yaml
23:evictionHard:
27:evictionPressureTransitionPeriod: 0s
33:imageGCHighThresholdPercent: 100
35:imageMinimumGCAge: 0s
$ docker exec lab-control-plane grep -A4 "^evictionHard" /var/lib/kubelet/config.yaml
evictionHard:
  imagefs.available: 0%
  nodefs.available: 0%
  nodefs.inodesFree: 0%
```

The disk report, run inside the node container (trimmed):
```text
$ docker exec -i lab-control-plane bash -s < scripts/disk-report.sh

== Node: lab-control-plane  (2026-12-07T05:50:32Z)

== File system usage (df -h)
Filesystem      Size  Used Avail Use% Mounted on
/dev/sdd       1007G  160G  796G  17% /var
-- paths the kubelet uses
Filesystem      Size  Used Avail Use% Mounted on
overlay        1007G  161G  796G  17% /
/dev/sdd       1007G  161G  796G  17% /var

== Inode usage (df -i), file systems above 0 percent
Filesystem       Inodes   IUsed    IFree IUse% Mounted on
/dev/sdd       67108864 5453916 61654948    9% /var

== Biggest folders under /var/lib (top 10)
  1453.1 MiB  /var/lib
  1318.2 MiB  /var/lib/containerd
   926.4 MiB  /var/lib/containerd/io.containerd.snapshotter.v1.overlayfs
   388.9 MiB  /var/lib/containerd/io.containerd.content.v1.content
   127.5 MiB  /var/lib/etcd
   127.5 MiB  /var/lib/etcd/member

== Container images (crictl)
IMAGE                                           TAG                  IMAGE ID            SIZE
docker.io/curlimages/curl                       latest               08dd542089215       10.9MB
docker.io/library/python                        3.13-alpine          67fd5f7b4b120       17MB
docker.io/library/traefik                       v3.8.0               01cfccdef2fd9       64.2MB
docker.io/nginxinc/nginx-unprivileged           1.27-alpine          47ce8258a10e2       21MB
registry.k8s.io/kube-apiserver-amd64            v1.36.1              315157c5c4d76       96.7MB
image count: 14

== Systemd journal
Archived and active journals take up 8M in the file system.

== Biggest container log files (/var/log/pods, top 10)
     0.1 MiB  /var/log/pods/kube-system_etcd-lab-control-plane_<id>/etcd/0.log
     0.1 MiB  /var/log/pods/kube-system_kube-apiserver-lab-control-plane_<id>/kube-apiserver/0.log
```

In this report the space is in `/var/lib/containerd` (images and snapshots). On a node with DiskPressure, the same list points to the real consumer. The pod triage script lists Failed pods and the recent `Evicted` warning events:

```bash
./scripts/pod-triage.sh <namespace>
```
