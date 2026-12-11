<#
.SYNOPSIS
  First look at a namespace: pods that are not Running or not Ready, restarts,
  the last state reason of each container, and the most recent Warning events.
.DESCRIPTION
  Read only. Same output as pod-triage.sh. Tested in Windows PowerShell 5.1.
  Exit code is 0 when the look worked (even if pods have problems), 1 if kubectl fails.
  Needs: kubectl in PATH.
.PARAMETER Namespace
  The namespace to look at.
.PARAMETER Events
  Number of recent Warning events to show (default 10).
.EXAMPLE
  .\pod-triage.ps1 lab
.EXAMPLE
  .\pod-triage.ps1 -Namespace lab -Events 5
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true, Position = 0)]
  [string]$Namespace,

  [ValidateRange(0, 1000)]
  [int]$Events = 10
)

$ErrorActionPreference = 'Stop'

if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) {
  [Console]::Error.WriteLine('kubectl not found in PATH')
  exit 1
}

function Get-KubectlJson {
  param([string[]]$KubectlArgs)
  $raw = & kubectl @KubectlArgs -o json
  if ($LASTEXITCODE -ne 0) {
    throw "kubectl $($KubectlArgs -join ' ') failed"
  }
  # Join the lines first: ConvertFrom-Json in 5.1 needs one string.
  return (($raw -join "`n") | ConvertFrom-Json)
}

function Join-OrDash {
  param([object[]]$Values)
  $items = @($Values | Where-Object { $_ })
  if ($items.Count -eq 0) { return '-' }
  return ($items -join ',')
}

try {
  $podList = Get-KubectlJson -KubectlArgs @('get', 'pods', '-n', $Namespace)
  $pods = @($podList.items)

  $rows = @()
  foreach ($pod in $pods) {
    $phase = [string]$pod.status.phase
    if ($phase -eq 'Succeeded') { continue }

    $readyCond = @($pod.status.conditions | Where-Object { $_.type -eq 'Ready' })
    $ready = 'no'
    if ($readyCond.Count -gt 0 -and $readyCond[0].status -eq 'True') { $ready = 'yes' }

    $statuses = @($pod.status.containerStatuses)
    $restarts = 0
    $waiting = @()
    $last = @()
    foreach ($cs in $statuses) {
      if ($null -eq $cs) { continue }
      $restarts += [int]$cs.restartCount
      if ($cs.state -and $cs.state.waiting) { $waiting += [string]$cs.state.waiting.reason }
      if ($cs.lastState -and $cs.lastState.terminated) { $last += [string]$cs.lastState.terminated.reason }
    }

    if ($phase -eq 'Running' -and $ready -eq 'yes' -and $restarts -eq 0) { continue }

    $rows += [pscustomobject]@{
      Name     = [string]$pod.metadata.name
      Phase    = $phase
      Ready    = $ready
      Restarts = $restarts
      Waiting  = (Join-OrDash $waiting)
      Last     = (Join-OrDash $last)
    }
  }

  Write-Output "== Pods that are not Running, not Ready or have restarts (namespace: $Namespace)"
  if ($rows.Count -eq 0) {
    Write-Output 'none'
  } else {
    $w = 4
    foreach ($r in $rows) { if ($r.Name.Length -gt $w) { $w = $r.Name.Length } }
    $fmt = "{0,-$w}  {1,-10}  {2,-5}  {3,-8}  {4,-18}  {5}"
    Write-Output ($fmt -f 'NAME', 'PHASE', 'READY', 'RESTARTS', 'WAITING', 'LAST-STATE')
    foreach ($r in $rows) {
      Write-Output ($fmt -f $r.Name, $r.Phase, $r.Ready, $r.Restarts, $r.Waiting, $r.Last)
    }
  }
  Write-Output "pods in namespace: $($pods.Count)"
  if ($pods.Count -eq 0) {
    [Console]::Error.WriteLine('note: no pods found. Check the namespace name with: kubectl get namespaces')
  }
  Write-Output ''
  Write-Output "== Recent Warning events (last $Events)"

  $evList = Get-KubectlJson -KubectlArgs @('get', 'events', '-n', $Namespace, '--field-selector', 'type=Warning')
  $evItems = @($evList.items | Where-Object { $_ } | Sort-Object -Property { [string]$_.lastTimestamp })
  if ($evItems.Count -eq 0 -or $Events -eq 0) {
    Write-Output 'none'
  } else {
    $recent = @($evItems | Select-Object -Last $Events)
    foreach ($e in $recent) {
      $msg = [string]$e.message
      if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 107) + '...' }
      # ConvertFrom-Json in PowerShell 7 turns timestamps into DateTime objects (5.1 keeps the text), so print them in UTC.
      $ts = [string]$e.lastTimestamp
      if ($e.lastTimestamp -is [datetime]) {
        $ts = $e.lastTimestamp.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
      }
      Write-Output ('{0}  {1}/{2}  {3}  {4}' -f $ts, $e.involvedObject.kind, $e.involvedObject.name, $e.reason, $msg)
    }
  }
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
}
