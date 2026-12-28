# Local data functions only. Never write the Orca response or usage CSV to disk.
function Read-LocalOps([string[]]$Options){
    $prev=$ErrorActionPreference
    try{
        $ErrorActionPreference='Continue'
        $res=& 'J:\Orca\resources\bin\orca.exe' orchestration @Options --environment local --full --json 2>$null
        $code=$LASTEXITCODE
    }finally{$ErrorActionPreference=$prev}
    if($code){throw 'runtime'}
    $obj=($res -join "`n")|ConvertFrom-Json
    if(!$obj.ok -or !$obj.result){throw 'response'}
    $obj.result
}

function Get-TaskInstant($Value){
    if(!$Value){return $null}
    $dt=[DateTimeOffset]::MinValue
    if([DateTimeOffset]::TryParse([string]$Value,[Globalization.CultureInfo]::InvariantCulture,[Globalization.DateTimeStyles]::AssumeUniversal,[ref]$dt)){return $dt.ToUniversalTime()}
}

function Get-DepartmentSample($Seats){
    $start=[DateTimeOffset]::Now
    $runs=Read-LocalOps @('run-list','--limit','20')
    if(!$runs.runs.Count){throw 'no runs'}
    $items=@();$count=0;$seen=@{};$excluded=0;$other=0;$done=@{}
    foreach($batch in $runs.runs){
        $rid=$batch.id
        $created=Get-TaskInstant $batch.created_at
        if(!$created -or $created -lt $start.AddHours(-168) -or $created -gt $start -or $rid -notmatch '^run_[a-f0-9]{12}$' -or $batch.legacy){continue}
        $workers=Read-LocalOps @('worker-list','--run',$rid,'--limit','100')
        if($workers.page.nextCursor -or $null -eq $workers.workers){throw 'incomplete'}
        $selected=@($workers.workers | Where-Object {$_.runId -ceq $rid -and $_.resource.worktreeId -match '::workspace:[a-f0-9-]{36}$' -and $Seats.ContainsKey(($_.resource.worktreeId -split '::workspace:')[-1])})
        if(!$selected.Count){continue}
        $jobs=Read-LocalOps @('task-list','--run',$rid)
        if($jobs.runId -cne $rid -or $jobs.tasks.Count -ne $jobs.count){throw 'task count'}
        $prior=$items.Count
        $mail=Get-DoneIndex $rid
        foreach($task in $jobs.tasks){
            $id=$task.id
            if($id -notmatch '^task_[a-f0-9]{12}$' -or $task.run_id -cne $rid -or $seen.ContainsKey($id)){throw 'identity'}
            $seen[$id]=$true
            $matching=@($selected|Where-Object {$_.taskId -ceq $id})
            if(!$matching.Count){$other++;continue}
            if($matching.Count -ne 1 -or @($workers.workers|Where-Object {$_.taskId -ceq $id}).Count -ne 1){$excluded++;continue}
            $w=$matching[0];$inst=($w.resource.worktreeId -split '::workspace:')[-1]
            if($w.dispatchId -notmatch '^ctx_[0-9a-f]{12}$'){throw 'dispatch'}
            $success=$null
            if($task.status -eq 'completed' -and $w.workerState -eq 'succeeded' -and $w.dispatchStatus -eq 'completed'){$success=$true}
            elseif($task.status -eq 'failed' -or $w.workerState -eq 'failed' -or $w.dispatchStatus -eq 'failed'){$success=$false}
            $from=Get-TaskInstant $task.created_at;$to=Get-TaskInstant $task.completed_at
            if(!$from -or $from -lt $start.AddHours(-168) -or $from -gt $start){$excluded++;continue}
            $seconds=if($from -and $to -and $to -ge $from){[math]::Round(($to-$from).TotalSeconds,1)}else{$null}
            $model=$w.projection.provider.model
            if($model -notmatch '^magpie/(group|auto)/[a-zA-Z0-9.\-]{1,60}$'){$model=''}
            $done[$id]=Get-DoneStatus $mail $id $w.dispatchId $success
            $items+=[ordered]@{id=$id;run=$rid;dispatch=$w.dispatchId;dept=$Seats[$inst];success=$success;seconds=$seconds;model=$model;created=if($from){$from.ToString('o')}else{''};ended=if($to){$to.ToString('o')}else{''}}
            # Only the in-memory sample needs this digest. Never include it in the cards or archives.
            $items[-1].meterIdentity=Get-OrcaMeterIdentity $w $items[-1]
        }
        if($items.Count -gt $prior){$count++}
    }
    if(!$count -or !$items.Count){throw 'no attributable tasks'}
    [ordered]@{asOf=$start.ToString('yyyy-MM-ddTHH:mm:sszzz');runs=$count;excluded=$excluded;other=$other;items=$items;done=$done}
}

function Get-PiUsage($Claims,[int]$Hours=168){
    $prev=$ErrorActionPreference
    try{
        $ErrorActionPreference='Continue'
        $csv=& 'J:\Apps\Magpie\magpie.com' usage --csv --last "${Hours}h" --agent pi 2>$null
        $code=$LASTEXITCODE
    }finally{$ErrorActionPreference=$prev}
    if($code -or !$csv){throw 'usage'}
    $rows=@($csv|ConvertFrom-Csv)
    if(!$rows.Count){throw 'no usage'}
    foreach($field in 'agent','served_model','status','input_tokens','output_tokens','cost_usd','request_id','response_id','time'){
        if($field -notin $rows[0].psobject.Properties.Name){throw 'usage schema'}
    }
    $auto=Get-AutoPiClaims $rows $Claims.orders
    Measure-PiRows $rows $Claims $auto
}

function Resolve-LocalProof($File){
    $path=[string]$File.path
    if(!$File.title -or $File.sha -cnotmatch '^[A-F0-9]{64}$'){throw 'receipt'}
    $uri=Get-Asset $path
    $valid=[bool]$uri -and (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ceq $File.sha
    [ordered]@{title=$File.title;available=$valid;href=if($valid){$uri}else{''}}
}

function Get-ProjectCards($Register){
    $seen=@{}
    foreach($p in $Register){
        if(!$p.name -or $seen.ContainsKey($p.name) -or !$p.owner -or !$p.next -or !$p.milestones.Count){throw 'project'}
        $seen[$p.name]=$true;$used=@{}
        $steps=@(foreach($m in $p.milestones){
            if(!$m.title -or $used.ContainsKey($m.title) -or !$m.criterion -or $m.status -notin '已验收','待核','待决定','暂缓'){throw 'step'}
            $used[$m.title]=$true
            $proofs=@(foreach($f in $m.files){Resolve-LocalProof $f})
            $state=$m.status
            if($state -eq '已验收' -and (!$proofs.Count -or @($proofs|Where-Object {!$_.available}).Count)){$state='证据缺失'}
            [ordered]@{title=$m.title;status=$state;criterion=$m.criterion;files=$proofs}
        })
        [ordered]@{name=$p.name;owner=$p.owner;next=$p.next;tasks=@($p.tasks);milestones=$steps}
    }
    if(!$seen.Count){throw 'no projects'}
}

function Get-PerformanceCards($Register,$Sample,$Names,[string]$Origin){
    if($Register.schema -ne 1 -or !$Sample.items.Count -or !$Sample.asOf -or $Names.Count -ne 6){throw 'source'}
    $receipts=@{};$seen=@{};$bins=@{}
    foreach($k in $Names.Keys){$bins[$k]=@()}
    foreach($r in $Register.records){
        if(!$r.id -or $receipts.ContainsKey($r.id) -or !$r.title -or !$Names.ContainsKey($r.dept)){throw 'duplicate receipt'}
        foreach($field in 'accepted','rework'){if($null -ne $r.$field -and $r.$field -isnot [bool]){throw 'verdict'}}
        foreach($field in 'tokens','cost'){
            if($null -ne $r.$field -and ($r.$field -is [string] -or $r.$field -is [bool] -or $r.$field -lt 0 -or [double]::IsNaN([double]$r.$field) -or [double]::IsInfinity([double]$r.$field))){throw 'negative value'}
        }
        if($null -ne $r.tokens -and [math]::Truncate([double]$r.tokens) -ne $r.tokens){throw 'tokens'}
        if($null -ne $r.cost -and $r.currency -cnotmatch '^[A-Z]{3}$'){throw 'currency'}
        $receipts[$r.id]=$r
    }
    foreach($t in $Sample.items){
        if($t.id -cnotmatch '^task_[0-9a-f]{12}$' -or $t.run -cnotmatch '^run_[0-9a-f]{12}$' -or $t.dispatch -cnotmatch '^ctx_[0-9a-f]{12}$' -or $seen.ContainsKey($t.id) -or $seen.ContainsKey($t.dispatch) -or !$bins.ContainsKey($t.dept)){throw 'ambiguous task'}
        $seen[$t.id]=$true;$seen[$t.dispatch]=$true
        if(($null -ne $t.success -and $t.success -isnot [bool]) -or ($null -ne $t.seconds -and $t.seconds -lt 0)){throw 'task'}
        $r=$receipts[$t.id];$record=[ordered]@{id=$t.id;run=$t.run;title='未登记验收说明';success=$t.success;accepted=$null;rework=$null;seconds=$t.seconds;tokens=$null;cost=$null;currency='';model=$t.model;href='';created=$t.created;ended=$t.ended}
        if($r){
            if($r.run -cne $t.run -or $r.dispatch -cne $t.dispatch -or $r.dept -cne $t.dept){throw 'receipt mismatch'}
            $proof=Resolve-LocalProof $r.proof
            $record.title=$r.title
            if($proof.available){
                $record.href=$proof.href
                if($r.accepted -ne $true -or $t.success -eq $true){$record.accepted=$r.accepted}
                $record.rework=$r.rework
            }
            if($null -ne $r.tokens -or $null -ne $r.cost){
                if(!$r.meter){throw 'billing proof required'}
                $bill=Resolve-LocalProof $r.meter
                if($bill.available){
                    $marker='ORDER-METER '+$r.run+' '+$r.id+' '+$r.dispatch+' '+$r.dept+' '+$r.currency+' '+$r.cost+' '+$r.tokens
                    $lines=[IO.File]::ReadAllLines($r.meter.path,[Text.UTF8Encoding]::new($false,$true))
                    if(@($lines|Where-Object {$_ -ceq $marker}).Count -eq 1){$record.tokens=$r.tokens;$record.cost=$r.cost;$record.currency=$r.currency;$record.meter=$bill.href}
                }
            }
        }
        $bins[$t.dept]+=$record
    }
    $rows=@(foreach($k in ($Names.Keys|Sort-Object)){[ordered]@{dept=$Names[$k];items=$bins[$k]}})
    [ordered]@{asOf=$Sample.asOf;source=$Origin;rows=$rows;runs=$Sample.runs;excluded=$Sample.excluded;other=$Sample.other}
}
