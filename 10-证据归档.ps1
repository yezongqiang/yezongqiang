# Only explicit, locally reviewed identifiers are eligible for cost allocation.
function Get-ArchiveDigest([string]$Text){
    $h=[Security.Cryptography.SHA256]::Create()
    try{return [BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace('-','')}finally{$h.Dispose()}
}

function Get-DoneIndex([string]$Run){
    $result=@{}
    try{$inbox=Read-LocalOps @('inbox','--terminal',"run:$Run",'--limit','200')}catch{return $null}
    foreach($message in $inbox.messages){
        if($message.type -cne 'worker_done' -or $message.run_id -cne $Run){continue}
        try{$p=if($message.payload -is [string]){$message.payload|ConvertFrom-Json -ErrorAction Stop}else{$message.payload}}catch{continue}
        if($p.taskId -cnotmatch '^task_[0-9a-f]{12}$' -or $p.dispatchId -cnotmatch '^ctx_[0-9a-f]{12}$' -or $p.outcome -cnotin 'succeeded','failed'){continue}
        $key=$p.taskId+'|'+$p.dispatchId
        $hash=Get-ArchiveDigest (ConvertTo-Json -InputObject @($Run,$p.taskId,$p.dispatchId,$p.outcome,[string]$message.subject,[string]$message.body) -Compress)
        if($result.ContainsKey($key)){
            if($result[$key].digest -cne $hash){$result[$key]=@{state='conflict';digest='';files=@()}}
            continue
        }
        # Parse claims as data. Only a locally registered path may be opened.
        $parsed=Read-DeliveryV1 ([string]$message.body)
        $result[$key]=@{state=$p.outcome;digest=$hash;files=$parsed.files;standard=$parsed}
    }
    return $result
}

function Get-DoneStatus($Index,[string]$Id,[string]$Dispatch,$Success){
    $key=$Id+'|'+$Dispatch
    if($null -eq $Index){return @{state='unavailable';digest='';files=@()}}
    if(!$Index.ContainsKey($key)){return @{state='missing';digest='';files=@()}}
    $done=$Index[$key]
    if($null -ne $Success -and ($done.state -eq 'succeeded') -ne $Success){return @{state='conflict';digest='';files=@()}}
    return $done
}

function Test-OrderMatch($Row,$Target){
    return ($Row.run -ceq $Target.run -and $Row.id -ceq $Target.id -and $Row.dispatch -ceq $Target.dispatch -and $Row.dept -ceq $Target.dept)
}

function Get-EvidenceFile($File){
    $path=[string]$File.path
    if(!$path -or $File.sha -cnotmatch '^[A-F0-9]{64}$'){throw 'document'}
    if($path -cmatch '^J:/tmp/(?:rules-01-agents|rules-03-workflow|rules-05-locktable|nas-20261221-02-fixplan|nas-20261221-03-evidence|chatgpt-98-01-build|chatgpt-98-04-verify|gemini-99-01-fix|gemini-99-04-verify|joint-04-verify|rename-sync-04-verify)\.md$'){
        $uri=''
        if((Test-Path -LiteralPath $path -PathType Leaf) -and !((Get-Item -LiteralPath 'J:\tmp').Attributes -band [IO.FileAttributes]::ReparsePoint)){
            $info=Get-Item -LiteralPath $path -Force
            if(!($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $info.Length){$uri=([uri]$info.FullName).AbsoluteUri}
        }
    }else{$uri=Get-Asset $path}
    $current=if($uri){(Get-FileHash -LiteralPath $path).Hash}else{''}
    $ok=$current -ceq $File.sha
    [ordered]@{title=[IO.Path]::GetFileName($path);sha=$File.sha;available=$ok;href=if($ok){$uri}else{''}}
}

function Join-OrderArchive($Cards,$Sample,$Rules,$Register,$Usage,[string]$MeterSource){
    $pool=@{};$review=@{};$known=@{};$baseline=@{};$bound=@{};$queue=@()
    foreach($t in $Sample.items){$pool[$t.id]=$t}
    foreach($r in $Register.records){$known[$r.id]=$r}
    foreach($r in $Rules.baseline.sample.items){$baseline[$r.id]=$r}
    foreach($r in $Rules.orders){
        if(!$r.id -or $review.ContainsKey($r.id) -or $known.ContainsKey($r.id) -or !$r.title -or ($null -ne $r.approved -and $r.approved -isnot [bool])){throw 'duplicate review'}
        if($r.approved -eq $true -and (!$r.documents.Count -or !$r.note)){throw 'missing documents'}
        $review[$r.id]=$r
    }
    foreach($r in $Rules.approvedTargets){
        if(!$r.id -or !$r.path -or !(Test-ArtifactName $r.path)){throw 'bad target'}
        if(!$bound.ContainsKey($r.id)){$bound[$r.id]=@()}
        if(@($bound[$r.id]|Where-Object {$_.path -eq $r.path}).Count){throw 'duplicate target'}
        $bound[$r.id]+=@($r)
    }
    foreach($row in $Cards.rows){foreach($v in $row.items){
        $t=$pool[$v.id];$id=$t.id;$v.dispatch=$t.dispatch
        $done=if($null -ne $Sample.done){$Sample.done[$id]}else{@{state=$t.done;digest=$t.digest;files=@()}}
        if(!$done -or $done.state -cnotin 'succeeded','failed','missing','unavailable','conflict'){throw 'missing receipt status'}
        if($done.state -in 'succeeded','failed' -and $done.digest -cnotmatch '^[A-F0-9]{64}$'){throw 'receipt hash'}
        $v.receipt=$done.state;$v.receiptDigest=$done.digest;$v.evidence=@();$v.note='';$v.initialGap=$false
        $v.gateway=$null
        if($MeterSource -eq '现场核对' -and $Usage.allocated.ContainsKey($id)){$v.gateway=$Usage.allocated[$id]}
        if($known.ContainsKey($id)){
            $r=$known[$id]
            $v.evidence=@([ordered]@{title=$r.proof.title;sha=$r.proof.sha;available=[bool]$v.href;href=$v.href})
        }elseif($review.ContainsKey($id)){
            $r=$review[$id]
            if(!(Test-OrderMatch $r $t)){throw 'order mismatch'}
            $v.title=$r.title;$v.note=$r.note;$v.initialGap=($r.cohort -eq 'original25')
            $v.evidence=@(foreach($f in $r.documents){Get-EvidenceFile $f})
            $complete=$v.evidence.Count -gt 0 -and !@($v.evidence|Where-Object {!$_.available}).Count
            if($complete -and $done.state -ceq 'succeeded' -and $t.success -eq $true -and $null -ne $r.approved){
                if($baseline.ContainsKey($id) -and $baseline[$id].digest -cne $done.digest){$v.receipt='conflict'}
                else{$v.accepted=$r.approved;$v.href=$v.evidence[0].href}
            }
        }
        $standard=$done.standard
        $cutoff=[DateTimeOffset]::Parse('2026-12-22T02:16:00+08:00')
        $created=Get-TaskInstant $t.created
        $required=(!$created -or $created -ge $cutoff)
        $v.delivery='旧版回执';$v.checks=@()
        if($null -eq $t.success -and !$done.digest){$v.delivery='等待回执'}
        elseif($required -or ($standard -and $standard.state -ne '缺少标准回执')){
            $v.delivery=if($standard){$standard.state}else{'缺少标准回执'}
            $v.checks=@($standard.checks|Where-Object {$_})
            $eligible=($standard.valid -and $done.state -eq 'succeeded' -and $t.success -eq $true)
            if($standard.valid -and ($standard.mode -eq 'FILE' -or $bound.ContainsKey($id))){
                $targets=$bound[$id];$matched=@();$agree=($standard.mode -eq 'FILE' -and $targets.Count -gt 0 -and $targets.Count -eq $done.files.Count)
                foreach($r in $targets){
                    if(!(Test-OrderMatch $r $t)){throw 'target mismatch'}
                    $files=@($done.files|Where-Object {$_.path -ceq $r.path})
                    if($files.Count -ne 1){$agree=$false;continue}
                    $proof=Get-EvidenceFile $files[0];$matched+=@($proof)
                    if(!$proof.available){$agree=$false}
                    if($v.accepted -eq $true -and !@($v.evidence|Where-Object {$_.available -and $_.sha -ceq $proof.sha -and $_.href -ceq $proof.href}).Count){$agree=$false}
                }
                if(!$v.evidence.Count){$v.evidence=$matched}
                if(!$agree){$v.delivery='文件声明不符';$eligible=$false}
                if($agree -and $v.accepted -ne $true){$v.note='文件声明与现场指纹匹配，尚待核验授权与业务结果。'}
                if($standard.verdict -ne 'PASS'){$eligible=$false}
            }
            if($v.accepted -eq $true){
                $approval=if($known.ContainsKey($id)){$known[$id]}else{$review[$id]}
                if(!$eligible -or !$approval.reviewedDigest -or $approval.reviewedDigest -cne $done.digest){$v.accepted=$null;$v.href=''}
            }
        }
        if($v.receipt -eq 'conflict'){$v.accepted=$null;$v.href='';$v.note='回执不一致，需复查原单。'}
        $v.archiveState=if($v.receipt -eq 'conflict'){'回执冲突'}elseif($v.success -eq $false){'执行失败'}elseif($v.accepted -eq $true){'已证交付'}elseif($v.evidence.Count -and @($v.evidence|Where-Object {!$_.available}).Count){'证据变化'}elseif($v.evidence.Count){'文件待核'}elseif($v.receipt -eq 'succeeded'){'仅有回执'}else{'回执待核'}
        if($v.accepted -eq $false){$v.archiveState='验收未过'}
        $v.archiveUrl=''
        if($null -eq $t.success){continue}
        $entry=[ordered]@{schema='order-proof/1';run=$t.run;id=$id;dispatch=$t.dispatch;dept=$t.dept;created=$t.created;ended=$t.ended;success=$t.success;receipt=$v.receipt;digest=$done.digest;accepted=$v.accepted;state=$v.archiveState;rework=$v.rework;files=$v.evidence;gateway=$v.gateway;meter=$v.meter;tokens=$v.tokens;cost=$v.cost;currency=$v.currency}
        $entry.title=$v.title;$entry.note=$v.note
        if($v.delivery -ne '旧版回执'){$entry.delivery=$v.delivery;$entry.checks=$v.checks}
        $payload=$entry|ConvertTo-Json -Depth 8 -Compress
        $digest=Get-ArchiveDigest $payload
        $folder=Join-Path $PSScriptRoot '13-归档'
        $file=Join-Path $folder ($id+'-'+$digest+'.json')
        $v.archiveUrl=([uri]$file).AbsoluteUri
        $queue+=@([ordered]@{path=$file;sha=$digest;json=$payload})
    }}
    return $queue
}

function Save-OrderArchive($Queue){
    $folder=Join-Path $PSScriptRoot '13-归档'
    if(!(Test-Path -LiteralPath $folder)){[void][IO.Directory]::CreateDirectory($folder)}
    $dir=Get-Item -LiteralPath $folder -Force
    if(!$dir.PSIsContainer -or $dir.FullName -cne $folder -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'archive path'}
    $added=0
    foreach($row in $Queue){
        if((Split-Path -Parent $row.path) -cne $folder -or (Split-Path -Leaf $row.path) -cnotmatch '^task_[a-f0-9]{12}-[A-F0-9]{64}\.json$' -or (Get-ArchiveDigest $row.json) -cne $row.sha){throw 'archive path'}
        if(Test-Path -LiteralPath $row.path){
            if(((Get-Item -LiteralPath $row.path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or (Get-FileHash -LiteralPath $row.path).Hash -cne $row.sha){throw 'archive modified'}
            continue
        }
        $pending=Join-Path $folder ([guid]::NewGuid().ToString('N')+'.tmp')
        $stream=[IO.File]::Open($pending,'CreateNew','Write','None')
        try{$b=[Text.Encoding]::UTF8.GetBytes($row.json);$stream.Write($b,0,$b.Length);$stream.Flush($true)}finally{$stream.Dispose()}
        if((Resolve-Path -LiteralPath $pending).Path -cne $pending -or [IO.Path]::GetFullPath($row.path) -cne $row.path -or (Get-FileHash -LiteralPath $pending).Hash -cne $row.sha){throw 'archive staging'}
        [IO.File]::Move($pending,$row.path);$added++
    }
    "archives=$($Queue.Count) added=$added reused=$($Queue.Count-$added)"
}

function Get-Claims($Rules,$Sample){
    $lookup=@{};$orders=@{};$invalid=@{};$projects=@{}
    foreach($row in $Sample.items){$orders[$row.id]=$row}
    foreach($claim in $Rules.billing){
        if($claim.kind -cnotin 'request_id','response_id' -or $claim.key -cnotmatch '^[0-9A-F]{64}$'){throw 'invalid claim'}
        $ref=$claim.kind+':'+$claim.key
        if($lookup.ContainsKey($ref) -or $invalid.ContainsKey($ref)){$invalid[$ref]=$true;$lookup.Remove($ref);continue}
        if(!$orders.ContainsKey($claim.id) -or !(Test-OrderMatch $claim $orders[$claim.id])){$invalid[$ref]=$true;continue}
        if(!$claim.proof -or $claim.proof.path -notmatch '\.md$' -or !(Resolve-LocalProof $claim.proof).available){$invalid[$ref]=$true;continue}
        $proof=[IO.File]::ReadAllText([string]$claim.proof.path,[Text.UTF8Encoding]::new($false,$true))
        $expected='PI-METER '+$claim.run+' '+$claim.id+' '+$claim.dispatch+' '+$claim.dept+' '+$claim.kind+' '+$claim.key
        if(@($proof -split '\r?\n'|Where-Object {$_ -ceq $expected}).Count -ne 1){$invalid[$ref]=$true;continue}
        if($claim.project){
            if($claim.project -cnotin '视频制作','量化投资 · A 股市场工作台','NAS 运维 · 群晖 DS220+' -or @($proof -split '\r?\n'|Where-Object {$_ -ceq ('PI-PROJECT '+$claim.id+' '+$claim.project)}).Count -ne 1){$invalid[$ref]=$true;continue}
            if($projects.ContainsKey($claim.id) -and $projects[$claim.id] -cne $claim.project){throw 'project conflict'}
            $projects[$claim.id]=$claim.project
        }
        $lookup[$ref]=$claim.id
    }
    return @{valid=$lookup;invalid=$invalid;orders=$orders;projects=$projects}
}

function Measure-PiRows($Rows,$Claims,$Auto=$null){
    if(!$Rows.Count){throw 'empty usage'}
    if(!$Auto){$Auto=@{state='offline';links=@{};checked=0;skipped=0}}
    $byTaskDay=@{};$autoLinked=0;$localChecks=@{};$outOfRange=0
    $keys=[Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $bad=@{};$groups=@{};$allocated=@{};$dup=0;$conflicts=0;$unkeyed=0;$unknown=0;$linked=0
    $excludedMoney=[decimal]0;$knownMoney=[decimal]0;$linkedMoney=[decimal]0
    $indexed=@(foreach($r in $Rows){
        if($r.agent -cne 'pi'){throw 'agent'}
        $refs=@(foreach($kind in 'request_id','response_id'){
            if(![string]::IsNullOrWhiteSpace($r.$kind)){$kind+':'+(Get-ArchiveDigest ([string]$r.$kind))}
        })
        $sig=Get-ArchiveDigest (ConvertTo-Json -InputObject @($r.request_id,$r.response_id,$r.time,$r.session,$r.served_model,$r.status,$r.input_tokens,$r.output_tokens,$r.cost_usd,$r.dispatch_id,$r.task_id,$r.run_id) -Compress)
        foreach($k in $refs){if($keys.ContainsKey($k) -and $keys[$k] -cne $sig){$bad[$k]=$true}else{$keys[$k]=$sig}}
        [pscustomobject]@{source=$r;refs=$refs;sig=$sig}
    })
    $seen=@{};$rebuffed=0;$unassignedPriced=0;$byDay=@{};$invalidTimes=0
    foreach($part in $indexed){
        $r=$part.source
        $priced=$r.cost_usd -match '^\d+(\.\d+)?$'
        $usd=if($priced){[decimal]::Parse($r.cost_usd,[Globalization.CultureInfo]::InvariantCulture)}else{[decimal]0}
        if(@($part.refs|Where-Object {$bad.ContainsKey($_)}).Count){$conflicts++;$excludedMoney+=$usd;continue}
        if($part.refs.Count -and $seen.ContainsKey($part.sig)){$dup++;continue}
        $seen[$part.sig]=$true
        $model=if($r.served_model -match '^[a-zA-Z0-9._/-]{1,72}$'){$r.served_model}else{'未标明模型'}
        if(!$groups.ContainsKey($model)){$groups[$model]=[ordered]@{model=$model;requests=0;ok=0;input=0L;output=0L;tokensKnown=0;costKnown=0;usd=[decimal]0;noId=0}}
        $g=$groups[$model];$g.requests++
        if([string]::IsNullOrWhiteSpace($r.request_id)){$g.noId++}
        if($r.status -match '^2\d\d$'){$g.ok++}
        $hasTokens=$r.input_tokens -match '^\d+$' -and $r.output_tokens -match '^\d+$'
        if($hasTokens){$g.input+=[long]$r.input_tokens;$g.output+=[long]$r.output_tokens;$g.tokensKnown++}
        if($priced){$g.usd+=$usd;$g.costKnown++;$knownMoney+=$usd;$unassignedPriced++}
        $day=Get-ReportDay $r.time
        if($day){
            if(!$byDay.ContainsKey($day)){$byDay[$day]=New-DailyUsage}
            $bucket=$byDay[$day];$bucket.requests++
            if($r.status -match '^2\d\d$'){$bucket.ok++}
            if($hasTokens){$bucket.input+=[long]$r.input_tokens;$bucket.output+=[long]$r.output_tokens;$bucket.tokensKnown++}
            if($priced){$bucket.usd+=$usd;$bucket.priced++}
        }else{$invalidTimes++}
        if(!$part.refs.Count){$unkeyed++;continue}
        $ids=@(foreach($k in $part.refs){if($Claims.valid.ContainsKey($k)){$Claims.valid[$k]}})
        $direct=$null
        foreach($k in $part.refs){
            if(!$Auto.links.ContainsKey($k)){continue}
            $direct=$Auto.links[$k]
            if(!$direct -or $direct.session -cne $r.session -or !$Claims.orders.ContainsKey($direct.id)){$ids+=@('invalid');break}
            $ids+=@($direct.id)
        }
        $ids=@($ids|Sort-Object -Unique)
        if($ids.Count -gt 1 -or $ids -contains 'invalid' -or @($part.refs|Where-Object {$Claims.invalid.ContainsKey($_)}).Count){$rebuffed++;continue}
        if(!$ids.Count){$unknown++;continue}
        $id=$ids[0];$order=$Claims.orders[$id]
        $time=Get-TaskInstant $r.time;$begin=Get-TaskInstant $order.created;$end=Get-TaskInstant $order.ended
        if(!$time -or !$begin -or $time -lt $begin -or ($order.ended -and !$end) -or ($end -and $time -gt $end)){$rebuffed++;$outOfRange++;continue}
        if(($r.task_id -and $r.task_id -cne $id) -or ($r.dispatch_id -and $r.dispatch_id -cne $order.dispatch) -or ($r.run_id -and $r.run_id -cne $order.run)){$rebuffed++;continue}
        if(!$byTaskDay.ContainsKey($day)){$byTaskDay[$day]=@{}}
        foreach($target in $allocated,$byTaskDay[$day]){
            if(!$target.ContainsKey($id)){$target[$id]=[ordered]@{requests=0;priced=0;usd=[decimal]0;tokensKnown=0;input=0L;output=0L;models=@();project=if($Claims.projects){$Claims.projects[$id]}else{$null};autoLinked=0}}
            $v=$target[$id];$v.requests++
            if($direct){$v.autoLinked++}
            if($model -notin $v.models){$v.models+=@($model)}
            if($priced){$v.priced++;$v.usd+=$usd}
            if($hasTokens){$v.tokensKnown++;$v.input+=[long]$r.input_tokens;$v.output+=[long]$r.output_tokens}
        }
        $linked++
        if($direct){
            $autoLinked++
            if($null -ne $direct.localCost -and $priced){
                if(!$localChecks.ContainsKey($id)){$localChecks[$id]=@{count=0;local=[decimal]0;gateway=[decimal]0}}
                $pair=$localChecks[$id];$pair.count++;$pair.local+=[decimal]$direct.localCost;$pair.gateway+=$usd
            }
        }
        if($priced){$linkedMoney+=$usd;$unassignedPriced--}
    }
    if($Rows.Count -ne $conflicts+$dup+$unkeyed+$unknown+$rebuffed+$linked){throw 'reconciliation'}
    foreach($target in (@($allocated)+@($byTaskDay.Values))){foreach($v in $target.Values){if(!$v.priced){$v.usd=$null};if(!$v.tokensKnown){$v.input=$null;$v.output=$null}}}
    $pricedLinked=0;foreach($v in $allocated.Values){$pricedLinked+=$v.priced}
    $audit=[ordered]@{raw=$Rows.Count;duplicates=$dup;conflicts=$conflicts;excludedUSD=$excludedMoney;unkeyed=$unkeyed;unmatched=$unknown;rejected=$rebuffed;linked=$linked;invalidClaims=$Claims.invalid.Count;linkedUSD=if($pricedLinked){$linkedMoney}else{$null};unassignedUSD=($knownMoney-$linkedMoney);unassignedCount=($unknown+$unkeyed+$rebuffed)}
    if(!$unassignedPriced){$audit.unassignedUSD=$null}
    $audit.autoState=$Auto.state;$audit.autoLinked=$autoLinked;$audit.outOfRange=$outOfRange
    $audit.checkedSessions=$Auto.checked;$audit.skippedSessions=$Auto.skipped
    [ordered]@{asOf=[DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz');duplicates=$dup;rows=@($groups.Values|Sort-Object {$_.requests} -Descending);audit=$audit;allocated=$allocated;allocationsByDay=$byTaskDay;byDay=$byDay;invalidTimes=$invalidTimes;localChecks=$localChecks}
}
