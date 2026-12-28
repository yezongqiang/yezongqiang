# Local calendar dates use the Windows host time zone, including for UTC task records.
function Get-ReportDay($Instant){
    $value=Get-TaskInstant $Instant
    if($value){return $value.ToLocalTime().ToString('yyyy-MM-dd')}
    return ''
}

function New-DailyUsage {
    [ordered]@{requests=0;ok=0;input=0L;output=0L;tokensKnown=0;priced=0;usd=[decimal]0}
}

function Get-GmDayAttribution($Meter,$Date,$Usage,$Items){
    if($null -eq $Meter.allocationsByDay){return $null}
    $buckets=$Meter.allocationsByDay[$Date]
    $state=$Meter.audit.autoState
    if($state -notin 'ok','partial','unavailable','offline'){$state='unavailable'}
    if($state -in 'unavailable','offline' -and !$buckets){return $null}
    $requests=0;$priced=0;$usd=[decimal]0
    # Match the whole sample once. A task may have requests on either side of midnight.
    $entries=@(foreach($line in $Items){
        $t=$line.job
        if(!$buckets -or !$buckets.ContainsKey($t.id)){continue}
        $g=$buckets[$t.id]
        if($g.requests -le 0 -or $g.priced -lt 0 -or $g.priced -gt $g.requests -or ($g.priced -and $null -eq $g.usd)){throw 'invalid daily allocation'}
        $requests+=$g.requests;$priced+=$g.priced
        $amount=$null
        if($g.priced){$amount=[decimal]$g.usd;$usd+=$amount}
        [ordered]@{id=$t.id;dept=$line.dept;title=$t.title;archiveUrl=$t.archiveUrl;requests=$g.requests;priced=$g.priced;usd=$amount;input=$g.input;output=$g.output;tokensKnown=$g.tokensKnown}
    })
    if($buckets -and $entries.Count -ne $buckets.Count){throw 'unknown order in daily allocations'}
    $remaining=$Usage.requests-$requests;$remainingPriced=$Usage.priced-$priced
    $remainingUsd=[decimal]$Usage.usd-$usd
    if($remainingPriced -lt 0 -or $remainingPriced -gt $remaining -or $remainingUsd -lt 0 -or (!$remainingPriced -and $remainingUsd -ne 0)){throw 'unbalanced daily allocation'}
    [ordered]@{state=$state;requests=$requests;priced=$priced;usd=if($priced){$usd}else{$null};unassigned=$remaining;unassignedPriced=$remainingPriced;unassignedUsd=if($remainingPriced){$remainingUsd}else{$null};items=$entries}
}

function New-GmReports($Snapshot,$Meter){
    $now=Get-TaskInstant $Snapshot.at
    if(!$now){throw 'daily time'}
    $perf=$Snapshot.performance
    $jobsLive=$perf.source -ceq '现场核对' -and (!$perf.asOf -or (Get-ReportDay $perf.asOf) -eq (Get-ReportDay $Snapshot.at))
    $useLive=$perf.usage.source -ceq '现场核对' -and $null -ne $Meter.byDay -and (!$Meter.asOf -or (Get-ReportDay $Meter.asOf) -eq (Get-ReportDay $Snapshot.at))
    $seen=@{};$items=@(foreach($row in $perf.rows){foreach($item in $row.items){
        if($seen.ContainsKey($item.id)){throw 'duplicate daily task'}
        $seen[$item.id]=$true
        [ordered]@{job=$item;dept=$row.dept;start=Get-ReportDay $item.created;end=Get-ReportDay $item.ended}
    }})
    $projects=@(foreach($p in $Snapshot.projects){
        [ordered]@{name=$p.name;owner=$p.owner;done=@($p.milestones|Where-Object {$_.status -eq '已验收'}).Count;total=$p.milestones.Count;next=$p.next}
    })
    $decisions=@(foreach($t in $Snapshot.tasks){if($t.status -eq '待决定'){[ordered]@{title=$t.title;owner=$t.owner;next=$t.next}}})
    foreach($offset in 0,-1){
        $date=$now.ToLocalTime().Date.AddDays($offset).ToString('yyyy-MM-dd')
        $notes=@();$opened=0;$ended=0;$success=0;$failed=0;$accepted=0;$waiting=0
        $orders=@(if($jobsLive){foreach($line in $items){
            $t=$line.job
            if($line.start -eq $date){$opened++}
            if($line.end -ne $date){continue}
            $ended++
            if($t.success -eq $true){$success++}elseif($t.success -eq $false){$failed++;$notes+="执行失败 · $($line.dept) · $($t.id)"}
            else{$notes+="结束状态待核 · $($t.id)"}
            if($t.accepted -eq $true){$accepted++}elseif($t.success -eq $true -and $null -eq $t.accepted){$waiting++}
            if($t.archiveState -in '回执冲突','证据变化','验收未过' -or $t.delivery -in '缺少标准回执','格式异常','文件声明不符' -or $t.delivery -match 'FAIL|BLOCKED'){
                $notes+="$($line.dept) · $($t.id) · $($t.delivery) · $($t.archiveState)"
            }
            [ordered]@{id=$t.id;dept=$line.dept;title=$t.title;success=$t.success;accepted=$t.accepted;delivery=$t.delivery;archiveState=$t.archiveState;archiveUrl=$t.archiveUrl}
        }})
        if(!$jobsLive){$notes+='未取得现场工单，不计入历史样本。';$opened=$null;$ended=$null;$success=$null;$failed=$null;$accepted=$null;$waiting=$null}
        elseif($perf.excluded -or $perf.other){$notes+="近七天样本内排除 $($perf.excluded) 张超窗或多次派单，另有 $($perf.other) 张未归入编号部门。"}
        if($waiting){$notes+="当日结束的成功工单中，$waiting 张尚待交付核验。"}
        $usage=$null;$attribution=$null
        if($useLive){
            $usage=New-DailyUsage
            if($Meter.byDay.ContainsKey($date)){foreach($key in @($usage.Keys)){$usage[$key]=$Meter.byDay[$date].$key}}
            if(!$usage.priced){$usage.usd=$null}
            if($jobsLive){$attribution=Get-GmDayAttribution $Meter $date $usage $items}
            if($jobsLive -and $Meter.audit.autoState -in 'unavailable','partial'){$notes+='部分自动归属依据未取得，未核实的请求未分摊。'}
            if($usage.priced -lt $usage.requests){$notes+="当日 Pi 有 $($usage.requests-$usage.priced) 条缺少金额，已知小计不代表全部成本。"}
            if($Meter.invalidTimes){$notes+="七天用量中有 $($Meter.invalidTimes) 条时间不可用，已排除。"}
            if($Meter.audit.conflicts){$notes+="七天用量中有 $($Meter.audit.conflicts) 条同号冲突，已隔离。"}
        }else{$notes+='未取得现场 Pi 计量，不以零代替。'}
        foreach($p in $Snapshot.projects){foreach($m in $p.milestones){if($m.status -eq '证据缺失'){$notes+="项目证据缺失 · $($p.name) · $($m.title)"}}}
        $result=[ordered]@{date=$date;at=$Snapshot.at;partial=($offset -eq 0);ordersLive=$jobsLive;usageLive=$useLive;opened=$opened;ended=$ended;success=$success;failed=$failed;accepted=$accepted;waiting=$waiting;orders=$orders;usage=$usage;projects=$projects;decisions=$decisions;exceptions=$notes;href=''}
        $result.attribution=$attribution
        if($jobsLive -and $useLive -and $offset -eq -1){
            $result.href=([uri](Join-Path $PSScriptRoot "17-日报\$date.md")).AbsoluteUri
        }
        $result
    }
}

function Format-GmUsd($Priced,$Value){
    if(!$Priced -or $null -eq $Value){return '未核实'}
    'USD '+([decimal]$Value).ToString('0.000000######################',[Globalization.CultureInfo]::InvariantCulture)
}

function Format-GmReport($Day){
    if(!$Day.ordersLive -or !$Day.usageLive -or $Day.partial -or $Day.date -cnotmatch '^\d{4}-\d\d-\d\d$'){throw 'incomplete report'}
    $u=$Day.usage
    $price=Format-GmUsd $u.priced $u.usd
    $tokens=if($u.tokensKnown){"$($u.input) / $($u.output)"}else{'未核实'}
    $lines=@("# 总经理日报 · $($Day.date)",'',"采集于 $($Day.at)。按本机自然日统计 01–06。覆盖最近 20 批中近七天可唯一归属的工单。",'',
        '## 当日请求归属','')
    $a=$Day.attribution
    if($null -eq $a){$lines+='当日分摊未核实。'}else{
        $status=switch($a.state){'ok'{'已核对'} 'partial'{'部分核对'} 'offline'{'离线'} default{'未核实'}}
        $lines+="已归属 $($a.requests) 条，已知小计 $(Format-GmUsd $a.priced $a.usd)，金额覆盖 $($a.priced)/$($a.requests) 条。未归属 $($a.unassigned) 条，已知小计 $(Format-GmUsd $a.unassignedPriced $a.unassignedUsd)，金额覆盖 $($a.unassignedPriced)/$($a.unassigned) 条。"
        $lines+=@('',"按请求日统计，跨日工单分日列示。自动匹配$status。",'')
        foreach($r in $a.items){
            $key=if($r.archiveUrl){"[$($r.id)]($($r.archiveUrl))"}else{$r.id}
            $lines+="- $key · $($r.dept) · $($r.title) · $($r.requests) 条请求 · 有价 $($r.priced) 条 · 已知小计 $(Format-GmUsd $r.priced $r.usd)"
        }
    }
    $lines+=@('','## Pi 网关用量','',"HTTP 成功 $($u.ok)/$($u.requests)。输入 / 输出 Tokens 为 $tokens，共 $($u.tokensKnown) 条有用量。已知金额 $price，覆盖 $($u.priced)/$($u.requests) 条。网关总额已含已归属和未归属请求，分项不重复相加，也不与独立凭证累加。网关计价只供核对，不能据此认定实付或部门费用。",'',
        '## 工单概况','',"新建 $($Day.opened) 单，结束 $($Day.ended) 单，执行成功 $($Day.success) 单，失败 $($Day.failed) 单。结束单中已证交付 $($Day.accepted) 单，成功后待核 $($Day.waiting) 单。",'',
        '## 异常与提醒','')
    if(!$Day.exceptions.Count){$lines+='- 本次样本未发现异常。'}
    foreach($issue in $Day.exceptions){$lines+="- $issue"}
    $lines+=@('','## 待决定 · 采集时快照','')
    if(!$Day.decisions.Count){$lines+='- 无待决定事项。'}
    foreach($choice in $Day.decisions){$lines+="- $($choice.title) · $($choice.owner) · $($choice.next)"}
    $lines+=@('','## 项目进度 · 采集时快照','')
    foreach($p in $Day.projects){$lines+="- $($p.name) · $($p.owner) · 已验收 $($p.done)/$($p.total) · $($p.next)"}
    $lines+=@('','## 当日结束工单','')
    if(!$Day.orders.Count){$lines+='- 样本内没有当日结束工单。'}
    foreach($r in $Day.orders){
        $key=if($r.archiveUrl){"[$($r.id)]($($r.archiveUrl))"}else{$r.id}
        $lines+="- $key · $($r.dept) · $($r.title) · $($r.archiveState) · $($r.delivery)"
    }
    $lines+=@('','采集日的验收状态对照结束日工单，不能用作当日签字数量。项目进度不回推历史。','')
    return ($lines -join "`n")
}

function Save-GmReport($Day){
    $old=$null
    $body=Format-GmReport $Day
    $folder="$PSScriptRoot\17-日报"
    if(!(Test-Path -LiteralPath $folder)){[void][IO.Directory]::CreateDirectory($folder)}
    $dir=Get-Item -LiteralPath $folder -Force
    if(!$dir.PSIsContainer -or $dir.FullName -cne $folder -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'unsafe folder'}
    $target=Join-Path $folder ($Day.date+'.md')
    if(Test-Path -LiteralPath $target){
        $file=Get-Item -LiteralPath $target -Force
        if($file.PSIsContainer -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'unsafe file'}
        $old=[IO.File]::ReadAllText($target,[Text.UTF8Encoding]::new($false,$true))
        if(!$old.StartsWith("# 总经理日报 · $($Day.date)`n`n采集于 ",[StringComparison]::Ordinal)){throw 'foreign report'}
        if(($old -replace '(?m)^采集于 [^。]+。','') -ceq ($body -replace '(?m)^采集于 [^。]+。','')){return 'daily=reused'}
        $backup=Join-Path $folder ($Day.date+'-'+(Get-FileHash -LiteralPath $target).Hash+'.md')
        if(!(Test-Path -LiteralPath $backup)){[IO.File]::Copy($target,$backup,$false)}
        if((Get-FileHash -LiteralPath $backup).Hash -cne (Get-FileHash -LiteralPath $target).Hash){throw 'backup mismatch'}
    }
    $temp=Join-Path $folder ([guid]::NewGuid().ToString('N')+'.tmp')
    $stream=[IO.File]::Open($temp,'CreateNew','Write','None')
    try{$bytes=[Text.Encoding]::UTF8.GetBytes($body);$stream.Write($bytes,0,$bytes.Length);$stream.Flush($true)}finally{$stream.Dispose()}
    if((Resolve-Path -LiteralPath $temp).Path -cne $temp -or [IO.Path]::GetFullPath($target) -cne $target){throw 'report path'}
    if($old){if([IO.File]::ReadAllText($target) -cne $old){throw 'report changed'};[IO.File]::Replace($temp,$target,[NullString]::Value)}else{[IO.File]::Move($temp,$target)}
    if([IO.File]::ReadAllText($target) -cne $body){throw 'readback'}
    "daily=saved date=$($Day.date)"
}
