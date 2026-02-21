param(
  [string]$Namespace = "default",
  [string]$DbHost = "postgres-pgpool",
  [string]$DbUser = "postgres",
  [string]$DbName = "adminerdb",
  [string]$SecretName = "postgres-credentials",
  [int]$Clients = 20,
  [int]$Jobs = 4,
  [int]$DurationSeconds = 120,
  [int]$PreFailoverDelaySeconds = 20,
  [int]$FailoverTimeoutSeconds = 180,
  [switch]$RampLoad,
  [int]$RampStartClients = 5,
  [int]$RampStepClients = 5,
  [int]$RampMaxClients = 60,
  [int]$RampStepDurationSeconds = 30,
  [int]$RampFailureThreshold = 1
)

$ErrorActionPreference = "Stop"

function Get-SecretValue {
  param(
    [string]$Name,
    [string]$Key
  )
  $b64 = kubectl get secret $Name -n $Namespace -o "jsonpath={.data.$Key}"
  if (-not $b64) {
    throw "Missing key '$Key' in secret '$Name'."
  }
  return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64))
}

function Get-PgRole {
  param([string]$PodName)
  $out = kubectl exec -n $Namespace $PodName -- env "PGPASSWORD=$script:DbPassword" psql -U $DbUser -d $DbName -tAc "select case when pg_is_in_recovery() then 'replica' else 'primary' end;" 2>$null
  return ($out | Out-String).Trim()
}

function Get-PostgresPods {
  $pods = kubectl get pods -n $Namespace -l app.kubernetes.io/component=postgresql,app.kubernetes.io/instance=postgres -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
  return @($pods -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match "^postgres-postgresql-" })
}

function Get-PrimaryPod {
  $pods = Get-PostgresPods
  foreach ($pod in $pods) {
    $role = Get-PgRole -PodName $pod
    if ($role -eq "primary") {
      return $pod
    }
  }
  throw "Unable to detect primary pod."
}

function Wait-ForPrimaryChange {
  param(
    [string]$OldPrimary,
    [int]$TimeoutSeconds
  )
  $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $deadline) {
    try {
      $newPrimary = Get-PrimaryPod
      if ($newPrimary -ne $OldPrimary) {
        return $newPrimary
      }
    } catch {
      # Ignore transient errors while pods restart.
    }
    Start-Sleep -Seconds 5
  }
  throw "Failover timeout: no new primary detected within $TimeoutSeconds seconds."
}

function Invoke-PgbenchPod {
  param(
    [string]$PodName,
    [int]$RunClients,
    [int]$RunJobs,
    [int]$RunDurationSeconds,
    [string]$LogPath
  )

  kubectl run $PodName -n $Namespace --image=postgres:17 --restart=Never --env="PGPASSWORD=$DbPassword" --command -- bash -lc "pgbench -h $DbHost -U $DbUser -d $DbName -c $RunClients -j $RunJobs -T $RunDurationSeconds -P 5" | Out-Null

  try {
    kubectl wait -n $Namespace --for=condition=Ready "pod/$PodName" --timeout=120s | Out-Null
  } catch {
    # Continue: pod may exit quickly depending on failures.
  }

  try {
    kubectl wait -n $Namespace --for=jsonpath='{.status.phase}'=Succeeded "pod/$PodName" --timeout="$($RunDurationSeconds + 300)s" | Out-Null
  } catch {
    # Collect logs/state even when benchmark fails.
  }

  $phase = (kubectl get pod -n $Namespace $PodName -o jsonpath='{.status.phase}' 2>$null | Out-String).Trim()
  $log = kubectl logs -n $Namespace $PodName 2>&1
  $log | Set-Content $LogPath
  kubectl delete pod -n $Namespace $PodName --ignore-not-found | Out-Null

  $failedTransactions = 0
  $tps = ""
  $mFailed = [regex]::Match(($log | Out-String), 'number of failed transactions:\s+(\d+)')
  if ($mFailed.Success) {
    $failedTransactions = [int]$mFailed.Groups[1].Value
  }
  $mTps = [regex]::Match(($log | Out-String), 'tps =\s+([0-9\.]+)')
  if ($mTps.Success) {
    $tps = $mTps.Groups[1].Value
  }

  return @{
    Phase = $phase
    FailedTransactions = $failedTransactions
    Tps = $tps
    LogPath = $LogPath
  }
}

$timestamp = Get-Date -Format "yyyyMMdd-HHmmss"
$artifactDir = Join-Path -Path "artifacts" -ChildPath "failover-$timestamp"
New-Item -ItemType Directory -Force -Path $artifactDir | Out-Null

$DbPassword = Get-SecretValue -Name $SecretName -Key "password"

"=== Failover Test Start: $(Get-Date -Format o) ===" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log")
"Namespace: $Namespace" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
"DB Host: $DbHost" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
"DB Name: $DbName" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
"Duration: $DurationSeconds seconds" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
if ($RampLoad) {
  "Ramp mode: enabled (start=$RampStartClients step=$RampStepClients max=$RampMaxClients stepDuration=$RampStepDurationSeconds failureThreshold=$RampFailureThreshold)" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
}

kubectl get pods -n $Namespace -o wide | Tee-Object -FilePath (Join-Path $artifactDir "pods-before.log")
kubectl get svc -n $Namespace | Tee-Object -FilePath (Join-Path $artifactDir "services.log")

$beforeRoles = @()
foreach ($pod in (Get-PostgresPods)) {
  $beforeRoles += "$pod $(Get-PgRole -PodName $pod)"
}
$beforeRoles | Set-Content (Join-Path $artifactDir "roles-before.log")

$primaryBefore = Get-PrimaryPod
"Primary before failover: $primaryBefore" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append

$initPod = "pgbench-init-$timestamp"
$loadPod = "pgbench-load-$timestamp"

kubectl run $initPod -n $Namespace --image=postgres:17 --restart=Never --env="PGPASSWORD=$DbPassword" --command -- bash -lc "pgbench -h $DbHost -U $DbUser -d $DbName -i"
kubectl wait -n $Namespace --for=jsonpath='{.status.phase}'=Succeeded "pod/$initPod" --timeout=300s | Out-Null
kubectl logs -n $Namespace $initPod > (Join-Path $artifactDir "pgbench-init.log")
kubectl delete pod -n $Namespace $initPod --ignore-not-found | Out-Null

if ($RampLoad) {
  $rampTable = @("clients,phase,failedTransactions,tps,log")
  $lastSuccessfulClients = 0
  $failureDetected = $false
  for ($currentClients = $RampStartClients; $currentClients -le $RampMaxClients; $currentClients += $RampStepClients) {
    $stagePod = "pgbench-ramp-$currentClients-$timestamp"
    $stageLog = Join-Path $artifactDir "pgbench-ramp-$currentClients.log"
    $stageJobs = [Math]::Min([Math]::Max(1, $currentClients), [Math]::Max(1, $Jobs))
    $result = Invoke-PgbenchPod -PodName $stagePod -RunClients $currentClients -RunJobs $stageJobs -RunDurationSeconds $RampStepDurationSeconds -LogPath $stageLog
    $rampTable += "$currentClients,$($result.Phase),$($result.FailedTransactions),$($result.Tps),$stageLog"

    if ($result.Phase -eq "Succeeded" -and $result.FailedTransactions -lt $RampFailureThreshold) {
      $lastSuccessfulClients = $currentClients
    } else {
      $failureDetected = $true
      "Ramp stop at clients=$currentClients (phase=$($result.Phase), failedTx=$($result.FailedTransactions))." | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
      break
    }
  }
  $rampTable | Set-Content (Join-Path $artifactDir "ramp-results.csv")
  if ($lastSuccessfulClients -le 0) {
    throw "Ramp mode found no successful load stage; cannot continue failover test."
  }
  $Clients = $lastSuccessfulClients
  if (-not $failureDetected) {
    "Ramp reached max clients without failures. Using clients=$Clients for failover phase." | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
  } else {
    "Using last successful ramp load: clients=$Clients for failover phase." | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
  }
}

kubectl run $loadPod -n $Namespace --image=postgres:17 --restart=Never --env="PGPASSWORD=$DbPassword" --command -- bash -lc "pgbench -h $DbHost -U $DbUser -d $DbName -c $Clients -j $Jobs -T $DurationSeconds -P 5" | Out-Null
kubectl wait -n $Namespace --for=condition=Ready "pod/$loadPod" --timeout=120s | Out-Null

Start-Sleep -Seconds $PreFailoverDelaySeconds
"Deleting primary pod: $primaryBefore at $(Get-Date -Format o)" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
kubectl delete pod -n $Namespace $primaryBefore | Out-Null

$primaryAfter = Wait-ForPrimaryChange -OldPrimary $primaryBefore -TimeoutSeconds $FailoverTimeoutSeconds
"Primary after failover: $primaryAfter" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append

try {
  kubectl wait -n $Namespace --for=jsonpath='{.status.phase}'=Succeeded "pod/$loadPod" --timeout=600s | Out-Null
} catch {
  # Continue and collect logs when load pod fails.
}

$loadPhase = (kubectl get pod -n $Namespace $loadPod -o jsonpath='{.status.phase}' 2>$null | Out-String).Trim()
$loadLogPath = Join-Path $artifactDir "pgbench-load.log"
$loadLog = kubectl logs -n $Namespace $loadPod 2>&1
$loadLog | Set-Content $loadLogPath
kubectl delete pod -n $Namespace $loadPod --ignore-not-found | Out-Null

$loadFailedTx = 0
$loadFailedMatch = [regex]::Match(($loadLog | Out-String), 'number of failed transactions:\s+(\d+)')
if ($loadFailedMatch.Success) {
  $loadFailedTx = [int]$loadFailedMatch.Groups[1].Value
}
"Load phase result: podPhase=$loadPhase failedTransactions=$loadFailedTx log=$loadLogPath" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append

$afterRoles = @()
foreach ($pod in (Get-PostgresPods)) {
  $afterRoles += "$pod $(Get-PgRole -PodName $pod)"
}
$afterRoles | Set-Content (Join-Path $artifactDir "roles-after.log")

kubectl get pods -n $Namespace -o wide | Tee-Object -FilePath (Join-Path $artifactDir "pods-after.log")
kubectl get events -n $Namespace --sort-by=.lastTimestamp | Select-Object -Last 80 | Set-Content (Join-Path $artifactDir "events-tail.log")

"=== Failover Test End: $(Get-Date -Format o) ===" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
"Artifacts written to: $artifactDir" | Tee-Object -FilePath (Join-Path $artifactDir "summary.log") -Append
