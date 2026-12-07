# Runbook: <problem name>

## Symptoms
- What you see: alert name, error message, pod status, user report

## Checks (run in this order)
```bash
kubectl get pods -n <namespace> -o wide
kubectl describe pod <pod> -n <namespace>
kubectl logs <pod> -n <namespace> --previous
kubectl get events -n <namespace> --sort-by=.lastTimestamp
```

## Cause
- What the checks showed, in one or two lines

## Fix
1. The exact steps or commands
2. How to roll back if the fix makes it worse

## Verify
- The command that shows it is fixed

## Prevention
- The alert, limit, probe or check that stops it next time

## Example output (from the lab)
- Trimmed real output from a local kind run, with the command above it
