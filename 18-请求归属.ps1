#Requires -Version 5.1
# Only a dispatch confirmed by local Orca metadata can establish the task side of a join.
function Get-OrcaMeterIdentity($Worker,$Order){
    $resource=$Worker.resource;$proj=$Worker.projection
    if($Worker.runId -cne $Order.run -or $Worker.taskId -cne $Order.id -or $Worker.dispatchId -cne $Order.dispatch -or
       $proj.host.kind -cne 'local' -or $proj.taskId -cne $Order.id -or $proj.runId -cne $Order.run -or $proj.dispatchId -cne $Order.dispatch -or
       $resource.ownerDispatchId -cne $Order.dispatch -or $resource.originDispatchId -cne $Order.dispatch -or
       $resource.endpointIncarnation -cnotmatch '^structured:([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})$'){return $null}
    Get-ArchiveDigest $Matches[1]
}

function Get-PiBoundary($Message,$Orders){
    # Restrict parsing to the fixed coordinator preamble. Never search tool output or quoted task text.
    if($Message.role -cne 'user'){return $null}
    $first=@($Message.content)[0];if($first.type -cne 'text' -or $first.text -isnot [string]){return $null}
    $parts=$first.text -split '(?m)^=== TASK ===\r?$',2
    if($parts.Count -ne 2){return $null}
    $header=$parts[0].Replace("`r`n","`n")
    if($header -cnotmatch '\AYou are working inside Orca, a multi-agent IDE\. You are a dispatched worker\.\nYour coordinator\x27s Orca session ID is: orca_session_id:[a-f0-9-]{36}\nYour task ID is: (task_[a-f0-9]{12})\nYour Orca session ID is: orca_session_id:([a-f0-9-]{36})\n'){return $null}
    $id=$Matches[1];$identity=Get-ArchiveDigest $Matches[2]
    if(!$Orders.ContainsKey($id)){return $null};$job=$Orders[$id]
    if($job.meterIdentity -cne $identity -or $job.dispatch -cnotmatch '^ctx_[a-f0-9]{12}$'){return $null}
    $ids=@([regex]::Matches($header,'--task-id (task_[a-f0-9]{12}) --dispatch-id (ctx_[a-f0-9]{12})\b'))
    if(!$ids.Count){return $null}
    foreach($m in $ids){if($m.Groups[1].Value -cne $id -or $m.Groups[2].Value -cne $job.dispatch){return $null}}
    $id
}

function Read-PiEvidence([string]$File,[string]$Session,$Orders){
    $index=@{};$current=$null;$n=0;$header=$false
    $f=Get-Item -LiteralPath $File -Force -ErrorAction Stop
    if($f.PSIsContainer -or ($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $f.Length -gt 67108864){throw 'invalid log'}
    $utf8=[Text.UTF8Encoding]::new($false,$true)
    $reader=[IO.StreamReader]::new($File,$utf8,$false)
    try{while($null -ne ($line=$reader.ReadLine())){
        if(!$line.Trim()){continue};$n++
        # Never propagate parser errors or payloads into a diagnostic, file or browser.
        try{$e=ConvertFrom-Json -InputObject $line -ErrorAction Stop}catch{throw 'invalid local row'}
        if($e -isnot [pscustomobject] -or !$e.type){throw 'invalid entry'}
        if($n -eq 1){
            if($e.type -cne 'session' -or $e.id -cne $Session -or $e.cwd -ine 'J:\斐讯' -or $e.parentSession){throw 'header mismatch'}
            $header=$true;continue
        }
        if($e.type -ceq 'session'){throw 'duplicate session header'}
        if($e.type -cne 'message'){continue}
        $msg=$e.message
        if($msg.role -ceq 'user'){$current=Get-PiBoundary $msg $Orders;continue}
        if($msg.role -cne 'assistant' -or $msg.provider -cne 'magpie' -or $msg.responseId -isnot [string] -or $msg.responseId -cnotmatch '^[a-zA-Z0-9_.:/-]{8,256}$'){continue}
        $ref='response_id:'+(Get-ArchiveDigest $msg.responseId)
        if($index.ContainsKey($ref) -or !$current){$index[$ref]=$null;continue}
        $amount=$msg.usage.cost.total
        if($amount -isnot [double] -and $amount -isnot [long] -and $amount -isnot [int] -and $amount -isnot [decimal]){$amount=$null}
        $index[$ref]=@{id=$current;localCost=$amount}
    }}finally{$reader.Dispose()}
    $now=Get-Item -LiteralPath $File -Force -ErrorAction Stop
    if(!$header -or $now.Length -ne $f.Length -or $now.LastWriteTimeUtc -ne $f.LastWriteTimeUtc){throw 'unstable log'}
    return $index
}

function Get-AutoPiClaims($Rows,$Orders){
    $result=@{state='unavailable';links=@{};checked=0;skipped=0}
    if(!$Orders.Count){return $result}
    $dir=Join-Path $env:USERPROFILE '.pi\agent\sessions\--J--斐讯--'
    try{
        $current=$env:USERPROFILE
        foreach($leaf in '.pi','agent','sessions','--J--斐讯--'){
            $current=Join-Path $current $leaf;$info=Get-Item -LiteralPath $current -Force -ErrorAction Stop
            if(!$info.PSIsContainer -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint)){return $result}
        }
        $groups=@($Rows|Where-Object {$_.session -cmatch '^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$' -and $_.response_id}|Group-Object session)
        $result.skipped=@($Rows|Where-Object {$_.response_id -and $_.session -cnotmatch '^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$'}).Count
        foreach($g in $groups){
            $sid=[string]$g.Name
            try{
                $files=[IO.Directory]::GetFiles($dir,"*_$sid.jsonl")
                if($files.Count -ne 1){$result.skipped++;continue}
                $local=Read-PiEvidence $files[0] $sid $Orders
            }catch{$result.skipped++;continue}
            $result.checked++
            foreach($ref in $local.Keys){
                if(!$local[$ref]){continue}
                if($result.links.ContainsKey($ref)){$result.links[$ref]=$null;continue}
                $entry=$local[$ref];$entry.session=$sid;$result.links[$ref]=$entry
            }
        }
        if($result.checked){$result.state=if($result.skipped){'partial'}else{'ok'}}
    }catch{return @{state='unavailable';links=@{};checked=0;skipped=1}}
    return $result
}
