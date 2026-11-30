param([string]$RepoRoot = (Get-Location).Path, [ValidateSet('Frozen','Independent','All')][string]$Dataset='Frozen')
$ErrorActionPreference='Stop'
$expectedModel='e7e440cacfc5926e4eab482bc9baad188eebedf2dbab22b21b3d49fcffac4239'
$sets=@(
 @{Name='Frozen';Path='Data\Williams_INAI6986_Frozen_Test_Set_v1_0.csv';Label='final_label';Count=40;Pos=20;Hash='495ec57c87f8bdc2fa77571621e90c882be485379088249f162601eac71fda2e'},
 @{Name='Independent';Path='Supplemental Evaluation\Independent_Robustness_Set\Independent_Robustness_Set_v1_0.csv';Label='reference_label';Count=20;Pos=9;Hash='c069343457ed8adae4af9da3dfc6840c201cc53025af044181c36abfb179ce50'}
) | Where-Object { $Dataset -eq 'All' -or $_.Name -eq $Dataset }
$health=Invoke-RestMethod 'http://127.0.0.1:8000/health'
if ($health.model_sha256 -ne $expectedModel -or $health.model_version -ne 'NB-v1' -or $health.model_loaded -ne $true) {throw 'Model integrity check failed'}
$jobs=@(foreach($s in $sets){
 $path=Join-Path $RepoRoot $s.Path
 if((Get-FileHash $path -Algorithm SHA256).Hash -ne $s.Hash){throw "Dataset hash mismatch: $($s.Name)"}
 $rows=@(Import-Csv -LiteralPath $path -Encoding UTF8)
 $labelField=$s.Label
 if($rows.Count -ne $s.Count -or @($rows | Where-Object {$_.$labelField -eq '1'}).Count -ne $s.Pos -or @($rows | Where-Object {$_.$labelField -notin @('0','1') -or -not $_.scenario_id -or -not $_.scenario_text}).Count -ne 0 -or @($rows.scenario_id | Sort-Object -Unique).Count -ne $rows.Count){throw "Dataset validation failed: $($s.Name)"}
 foreach($row in $rows){[pscustomobject]@{Set=$s.Name;Case=$row;Label=[int]$row.$labelField}}
})
$run=[guid]::NewGuid().ToString('N')
$out=Join-Path $env:USERPROFILE "IRIS_Ablation_Results\$Dataset-$run"
New-Item -ItemType Directory -Path $out -Force | Out-Null
$csv=Join-Path $out 'results.csv'
[ordered]@{run_id=$run;started_utc=[datetime]::UtcNow.ToString('o');dataset=$Dataset;expected_count=$jobs.Count;model_sha256=$expectedModel;datasets=@($sets);workflow='v3.1';script_version='1.1';impact='medium';urgency='low';critical_outage='no';active_security_incident='no';critical_recovery_failure='no'} | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $out 'manifest.json') -Encoding UTF8
$i=0
foreach($job in $jobs){
 $i++;$row=$job.Case;$id="ABL-$run-$($job.Set)-$($row.scenario_id)"
 $body=@{request_id=$id;scenario_text=$row.scenario_text;domain=$row.domain;impact='medium';urgency='low';critical_outage='no';active_security_incident='no';critical_recovery_failure='no'} | ConvertTo-Json -Compress
 Write-Host "[$i/$($jobs.Count)] $($job.Set) $($row.scenario_id)"
 try{
 $http=Invoke-WebRequest -Uri 'http://127.0.0.1:5678/webhook/it-work-triage-v31' -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -UseBasicParsing -TimeoutSec 120
 $http.Content | Set-Content (Join-Path $out "$id.json") -Encoding UTF8
 $r=$http.Content | ConvertFrom-Json
 if($http.StatusCode -ne 200){throw 'Response validation failed: HTTP status'}
 if($r.request_id -ne $id){throw 'Response validation failed: request ID'}
 if($r.status -ne 'assessed'){throw 'Response validation failed: assessment status'}
 if($r.attempt -ne 1){throw 'Response validation failed: attempt'}
 if($r.production_authorized -isnot [bool]){throw 'Response validation failed: authorization type'}
 if($r.production_authorized -ne $false){throw 'Response validation failed: authorization value'}
 if($r.classification.model_sha256 -ne $expectedModel){throw 'Response validation failed: model hash'}
 if($r.classification.model_version -ne 'NB-v1'){throw 'Response validation failed: model version'}
 if($r.classification.prediction_code -notin @(0,1)){throw 'Response validation failed: prediction code'}
 if($null -eq $r.classification.prediction_code){throw 'Response validation failed: prediction null'}
 if($r.alignment.health_engine_version -ne '1.1.0'){throw 'Response validation failed: alignment health version'}
 if($r.priority.engine_version -ne '1.0.0'){throw 'Response validation failed: priority version'}
 if($r.alignment.alignment_status -notin @('Aligned','Requires Review','Potential Conflict','Unmapped')){throw 'Response validation failed: alignment status'}
 if($r.priority.priority -notin @('P1','P2','P3','P4','Undetermined')){throw 'Response validation failed: priority status'}
 if($r.alignment.review_required -isnot [bool]){throw 'Response validation failed: alignment review type'}
 if($r.priority.review_required -isnot [bool]){throw 'Response validation failed: priority review type'}
 if($r.priority.provisional -isnot [bool]){throw 'Response validation failed: priority provisional type'}
 if($r.review_required -isnot [bool]){throw 'Response validation failed: integrated review type'}
 $a=($r.classification.prediction_code -eq 1)
 $b=($r.alignment.alignment_status -ne 'Aligned' -or $r.alignment.review_required -or $r.priority.review_required -or $r.priority.provisional -or $r.priority.priority -notin @('P3','P4'))
 $c=$r.review_required
 if($c -ne ($a -or $b) -or ($c -and $r.audit_state -ne 'pending_review') -or (-not $c -and $r.audit_state -ne 'routine_advisory')){throw 'Routing or audit state mismatch'}
 [pscustomobject]@{Dataset=$job.Set;Scenario=$row.scenario_id;Domain=$row.domain;ReferenceLabel=$job.Label;Classifier=[int]$a;RulesOnly=[int]$b;Integrated=[int]$c;Confidence=$r.classification.confidence;Alignment=$r.alignment.alignment_status;AlignmentReview=$r.alignment.review_required;Priority=$r.priority.priority;PriorityReview=$r.priority.review_required;Provisional=$r.priority.provisional;ReviewReasons=($r.review_reasons -join '; ');AuditState=$r.audit_state;ProductionAuthorized=$r.production_authorized;RequestId=$id;ModelSHA256=$r.classification.model_sha256} | Export-Csv -LiteralPath $csv -Append -NoTypeInformation -Encoding UTF8
 }catch{ "Stopped on $id : $($_.Exception.Message)" | Set-Content (Join-Path $out 'error.txt'); Write-Host "Partial results: $out";throw}
}
"Completed $i of $($jobs.Count)" | Set-Content (Join-Path $out 'complete.txt')
Write-Host "Results: $out"
Import-Csv $csv | Group-Object Dataset | ForEach-Object { $g=$_.Group; foreach($method in @('Classifier','RulesOnly','Integrated')){ $tp=@($g | Where-Object {$_.ReferenceLabel -eq '1' -and $_.$method -eq '1'}).Count; $fp=@($g | Where-Object {$_.ReferenceLabel -eq '0' -and $_.$method -eq '1'}).Count; $fn=@($g | Where-Object {$_.ReferenceLabel -eq '1' -and $_.$method -eq '0'}).Count; $tn=@($g | Where-Object {$_.ReferenceLabel -eq '0' -and $_.$method -eq '0'}).Count; [pscustomobject]@{Dataset=$_.Name;Method=$method;TP=$tp;FP=$fp;FN=$fn;TN=$tn} } } | Format-Table -AutoSize
