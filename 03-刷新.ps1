#Requires -Version 5.1
[CmdletBinding()]
param([switch]$Open,[switch]$Offline,[switch]$Check,[switch]$Scheduled)
$ErrorActionPreference='Stop'
$utf=[Text.UTF8Encoding]::new($false,$true)
[Console]::OutputEncoding=$utf
$root=Split-Path -Parent $PSScriptRoot
$memory=Join-Path $root '共享记忆'
$page=Join-Path $PSScriptRoot '02-总经理驾驶舱.html'
$template=Join-Path $PSScriptRoot '04-模板.html'
$reader=Join-Path $root '调度\18-接班摘要.ps1'
$roster=Join-Path $memory '01-公司花名册与路由现状.md'
$ledger=Join-Path $memory '03-总经理任务与决策接续.md'
$occupancy=Join-Path $memory '07-顶层在办占位表.md'
$orca='J:\Orca\resources\bin\orca.exe'

function Read-Section([string]$File,[string]$Tag,[string]$Header){
    $txt=[IO.File]::ReadAllText($File,$utf)
    $bounds=[regex]::Matches($txt,"(?m)^<!-- ${Tag}:(start|end) -->\r?$")
    if($bounds.Count -ne 2 -or $bounds[0].Groups[1].Value -ne 'start' -or $bounds[1].Groups[1].Value -ne 'end'){throw 'section'}
    $start=$bounds[0].Index+$bounds[0].Length
    $lines=$txt.Substring($start,$bounds[1].Index-$start).Trim() -split '\r?\n'
    $count=$Header.Split('|').Count-2
    if($lines.Count -lt 3 -or $lines[0].Trim() -cne $Header -or $lines[1].Trim() -ne ('|' + (' --- |' * $count))){throw 'header'}
    $seen=@{}
    foreach($line in $lines[2..($lines.Count-1)]){
        $s=$line.Trim()
        if($s -notmatch '^\|.+\|$'){throw 'row'}
        $v=@($s.Substring(1,$s.Length-2).Split('|')|ForEach-Object {$_.Trim()})
        $key=if($Tag -eq 'seats'){$v[3]}else{$v[0]}
        if($v.Count -ne $count -or $v -contains '' -or $seen.ContainsKey($key)){throw 'cells'}
        $seen[$key]=$true
        ,$v
    }
}

function Read-OrcaList([string]$Command){
    $saved=$ErrorActionPreference
    try {
        $ErrorActionPreference='Continue'
        $raw=& $orca $Command list --environment local --json 2>$null
        $rc=$LASTEXITCODE
    } finally {$ErrorActionPreference=$saved}
    if($rc){throw 'Orca unavailable'}
    $data=($raw -join "`n")|ConvertFrom-Json
    if(!$data.ok -or $data.result.truncated){throw 'incomplete'}
    return $data.result
}

function Get-SeatStates($trees,$agents){
    if($null -eq $trees.worktrees -or $null -eq $agents.agents -or !$trees.worktrees.Count){throw 'catalog'}
    $states=@{}
    foreach($t in $trees.worktrees){
        if(!$t.instanceId -or !$t.id -or $states.ContainsKey($t.instanceId)){throw 'identity'}
        $rows=@($agents.agents | Where-Object {$_.worktreeId -ceq $t.id})
        $states[$t.instanceId]=if(!$rows.Count){'无会话'}elseif($rows.state -contains 'working'){'工作中'}elseif(@($rows | Where-Object {$_.state -ne 'done'}).Count){'未核实'}else{'已结束'}
    }
    return $states
}

function Get-Asset([string]$Path,[switch]$Image){
    $joint='J:/tmp/部门与项目盘点-20261216/02-三项联合验收与交接.md'
    if(($Path -cne $joint -and $Path -notmatch '^J:/(Projects|配置备份|斐讯)/[^:?*"<>|#%\\]+$') -or $Path -match '/(\.{1,2}|[^/]*[. ])/|//' -or [IO.Path]::GetFullPath($Path) -ine $Path.Replace('/','\')){throw 'path'}
    $ext=[IO.Path]::GetExtension($Path)
    if($ext -notin '.jpg','.png','.webp','.mp4','.zip','.pdf','.md','.html' -or ($Image -and $ext -notin '.jpg','.png','.webp')){throw 'type'}
    $current='J:\'
    foreach($part in $Path.Substring(3).Split('/')){
        $current=Join-Path $current $part
        if(!(Test-Path -LiteralPath $current)){return ''}
        $item=Get-Item -Force -LiteralPath $current
        if($item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'redirect'}
    }
    if($item.PSIsContainer -or !$item.Length){return ''}
    if($Image){
        if($item.Length -gt 524288){return ''}
        $format=$ext.Substring(1).ToLowerInvariant().Replace('jpg','jpeg')
        return "data:image/$format;base64,"+[Convert]::ToBase64String([IO.File]::ReadAllBytes($item.FullName))
    }
    return ([uri]$item.FullName).AbsoluteUri
}

$temp=$null;$refreshLock=$null
$phase='读取工作表'
try {
    if(($Open -and $Check) -or ($Scheduled -and ($Open -or $Offline -or $Check))){throw 'arguments'}
    foreach($file in @($root,$memory,$PSScriptRoot,"$root\调度",$roster,$ledger,$occupancy,$reader,$template)){
        if((Get-Item -Force -LiteralPath $file).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'indirect input'}
    }
    $ops="$PSScriptRoot\06-经营数据.ps1";$projectFile="$PSScriptRoot\07-项目台账.json";$workFile="$PSScriptRoot\08-工单凭证.json"
    $archiveScript="$PSScriptRoot\10-证据归档.ps1";$policyFile="$PSScriptRoot\11-归档规则.json"
    $brief="$PSScriptRoot\14-日报与交付.ps1";$receipt="$root\调度\19-交付回执.ps1"
    $attributor="$PSScriptRoot\18-请求归属.ps1"
    foreach($f in $ops,$projectFile,$workFile,$archiveScript,$policyFile,$brief,$receipt,$attributor){if((Get-Item -LiteralPath $f -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'indirect file'}}
    if(!$Check){
        $phase='获取刷新锁';$lockName="$PSScriptRoot\.refresh.lock"
        if((Test-Path -LiteralPath $lockName) -and ((Get-Item -LiteralPath $lockName -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)){throw 'indirect lock'}
        $refreshLock=[IO.FileStream]::new($lockName,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None,4096,[IO.FileOptions]::DeleteOnClose)
    }
    $sources=@($roster,$ledger,$occupancy,$reader,$template,$ops,$projectFile,$workFile,$archiveScript,$policyFile,$brief,$receipt,$attributor)
    $hashes=(Get-FileHash -LiteralPath $sources).Hash -join ','
    . $ops
    . $receipt
    . $brief
    . $archiveScript
    . $attributor
    # Keep JSON as a Unicode string even when the parent shell uses a legacy code page.
    $out=& $reader -All -Json
    if($LASTEXITCODE){throw 'handover'}
    $summary=($out -join "`n")|ConvertFrom-Json
    if(!$summary.事项.Count -or $null -eq $summary.占位){throw 'empty'}
    $tasks=@(foreach($r in $summary.事项){[ordered]@{title=$r.事项;status=$r.状态;owner=$r.接手方;next=$r.下一步或停止条件;evidence=$r.验收依据}})
    $holds=@(foreach($r in $summary.占位){[ordered]@{target=$r.'对象/端口';owner=$r.负责人;since=$r.开始时间}})
    $states=@{};$live=$false
    if(!$Offline){
        try {
            $states=Get-SeatStates (Read-OrcaList worktree) (Read-OrcaList agent)
            $live=$true
        } catch { $states=@{} }
    }
    $phase='核对工位'
    $seatMap=@{};$deptNames=@{}
    $staff=@(foreach($r in (Read-Section $roster 'seats' '| 类别 | 工位 | 职责 | Orca 实例 ID |')){
        if($r[0] -notin '顶层','部门','总助','项目' -or $r[3] -notmatch '^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'){throw 'seat'}
        $state=if($states.ContainsKey($r[3])){$states[$r[3]]}else{'未核实'}
        if($r[0] -eq '部门' -and $r[1] -match '^(0[1-6]) '){$seatMap[$r[3]]=$Matches[1];$deptNames[$Matches[1]]=$r[1]}
        [ordered]@{group=$r[0];name=$r[1];role=$r[2];state=$state}
    })
    $phase='核对交付路径'
    $products=@(foreach($r in (Read-Section $ledger 'products' '| 产物 | 类型 | 本机路径 | 封面 | 说明 |')){
        $url=Get-Asset $r[2]
        $cover=if($r[3] -eq '-') {''}else{Get-Asset $r[3] -Image}
        [ordered]@{title=$r[0];kind=$r[1];href=$url;available=[bool]$url;preview=$cover;note=$r[4]}
    })
    $phase='核验项目与工单'
    $projects=@(Get-ProjectCards ([IO.File]::ReadAllText($projectFile,$utf)|ConvertFrom-Json))
    $register=[IO.File]::ReadAllText($workFile,$utf)|ConvertFrom-Json
    $policy=[IO.File]::ReadAllText($policyFile,$utf)|ConvertFrom-Json
    if($policy.schema -ne 1 -or !$policy.baseline.sample.items.Count){throw 'archive policy'}
    $sample=$policy.baseline.sample;$usage=$policy.baseline.usage
    $origin='留档样本';$meterOrigin='留档样本'
    if(!$Offline -and $live){try{$sample=Get-DepartmentSample $seatMap;$origin='现场核对'}catch{$sample=$policy.baseline.sample}}
    $claims=Get-Claims $policy $sample
    if(!$Offline){
        if($origin -ne '现场核对'){$claims=@{valid=@{};invalid=@{};orders=@{}}}
        try{$usage=Get-PiUsage $claims;$meterOrigin='现场核对'}catch{$usage=$policy.baseline.usage}
    }
    $performance=Get-PerformanceCards $register $sample $deptNames $origin
    $performance.usage=[ordered]@{source=$meterOrigin;asOf=$usage.asOf;rows=$usage.rows;duplicates=$usage.duplicates;audit=$usage.audit}
    $phase='核验归档凭证'
    $queue=@(Join-OrderArchive $performance $sample $policy $register $usage $meterOrigin)
    $links=@(foreach($p in @($ledger,$roster,$occupancy,"$memory\README.md","$PSScriptRoot\05-使用说明.md","$PSScriptRoot\09-用量与项目口径.md","$PSScriptRoot\12-归档与对账.md","$memory\08-全员交付标准.md")){
        $label=[IO.Path]::GetFileNameWithoutExtension($p) -replace '^\d+-','' -replace '^README$','共享记忆索引'
        [ordered]@{title=$label;href=([uri]$p).AbsoluteUri}
    })
    $phase='验证快照'
    $data=[ordered]@{at=[DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz');live=$live;tasks=$tasks;holds=$holds;staff=$staff;products=$products;links=$links;projects=$projects;performance=$performance}
    $data.daily=@(New-GmReports $data $usage)
    if($Scheduled -and (!$data.daily[1].ordersLive -or !$data.daily[1].usageLive)){throw 'required live sources absent'}
    $json=$data|ConvertTo-Json -Depth 12 -Compress
    if($json -match '(?i)\b(?:sk-[a-z0-9_-]{8,}|gh[pousr]_[a-z0-9]{10,}|github_pat_[a-z0-9_]{10,}|eyJ[a-z0-9_-]{10,}\.[a-z0-9_-]{10,}|Bearer\s+[a-z0-9_.-]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(?:api_?key|passw[o]rd|passwd|secret|cookie|auth_token|access_token|refresh_token)\s*[:=]|https?://[^\s<>]+\?[^\s<>]*(?:key|token|sig)=)'){throw 'sensitive'}
    $html=[IO.File]::ReadAllText($template,$utf)
    if([regex]::Matches($html,'__SNAPSHOT__').Count -ne 1){throw 'template'}
    $safe=$json.Replace('&','\u0026').Replace('<','\u003c').Replace('>','\u003e')
    $render=$html.Replace('__SNAPSHOT__',$safe)
    if($hashes -cne ((Get-FileHash -LiteralPath $sources).Hash -join ',')){throw 'input changed'}
    if(!$Check){
        $phase='校验既有快照'
        if(Test-Path -LiteralPath $page){
            if((Get-Item -LiteralPath $page -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'indirect output'}
            $previous=[IO.File]::ReadAllText($page,$utf)
            $limits=$html.Split([string[]]@('__SNAPSHOT__'),[StringSplitOptions]::None)
            if(!$previous.StartsWith($limits[0],[StringComparison]::Ordinal) -or !$previous.EndsWith($limits[1],[StringComparison]::Ordinal)){throw 'custom html'}
        }
        $phase='写入本地工单归档'
        Save-OrderArchive $queue
        if($data.daily[1].href){$phase='保存昨日结报';Save-GmReport $data.daily[1]}
        $phase='保存页面'
        $temp="$PSScriptRoot\$([guid]::NewGuid().ToString('N')).tmp"
        $stream=[IO.File]::Open($temp,'CreateNew','Write','None')
        try{$b=$utf.GetBytes($render);$stream.Write($b,0,$b.Length);$stream.Flush($true)}finally{$stream.Dispose()}
        if(Test-Path -LiteralPath $page){
            if((Get-Item -LiteralPath $page -Force).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'indirect output'}
            $old=[IO.File]::ReadAllText($page,$utf)
            $pair=$html.Split([string[]]@('__SNAPSHOT__'),[StringSplitOptions]::None)
            if(!$old.StartsWith($pair[0],[StringComparison]::Ordinal) -or !$old.EndsWith($pair[1],[StringComparison]::Ordinal)){throw 'custom html'}
            [IO.File]::Replace($temp,$page,[NullString]::Value)
        }else{[IO.File]::Move($temp,$page)}
    }
    "tasks=$($tasks.Count) decisions=$(@($tasks | Where-Object {$_.status -eq '待决定'}).Count) holds=$($holds.Count) seats=$($staff.Count) live=$live products=$(@($products|Where-Object {$_.available}).Count)/$($products.Count) check=$([bool]$Check)"
    "projects=$($projects.Count) orders=$($sample.items.Count) runs=$($sample.runs) source=$origin usage=$meterOrigin"
    "daily=$($data.daily[1].date) current=$($data.daily[0].date) ordersLive=$($data.daily[1].ordersLive) usageLive=$($data.daily[1].usageLive)"
    if($meterOrigin -eq '现场核对'){
        "meter=$($usage.audit.autoState) raw=$($usage.audit.raw) auto=$($usage.audit.autoLinked) linked=$($usage.audit.linked) orders=$($usage.allocated.Count) unassigned=$($usage.audit.unassignedCount) rejected=$($usage.audit.rejected)"
    }
    if($Open){$phase='打开已生成的页面';Start-Process -FilePath $page}
}catch{
    [Console]::Error.WriteLine("驾驶舱未能完成【$phase】。请查阅 05-使用说明.md，勿把旧快照当作当前状态。")
    exit 2
}finally{
    if($refreshLock){$refreshLock.Dispose()}
    if($temp -and (Test-Path -LiteralPath $temp) -and (Resolve-Path -LiteralPath $temp).Path -ceq $temp -and (Split-Path -Leaf $temp) -match '^[0-9a-f]{32}\.tmp$' -and (Split-Path -Parent $temp) -ceq $PSScriptRoot){Remove-Item -LiteralPath $temp -ErrorAction SilentlyContinue}
}
exit 0
