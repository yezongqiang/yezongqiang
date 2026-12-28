#Requires -Version 5.1
[CmdletBinding()]
param([switch]$DryRun,[switch]$Status,[switch]$Apply,[switch]$Remove,[switch]$RunNow)
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
if(@($Remove,$RunNow,$Status | Where-Object {$_}).Count -gt 1 -or ($Apply -and ($DryRun -or $Status))){throw '参数冲突'}
$name='Feixun-GM-Daily';$base='J:\斐讯\总经理驾驶舱'
$signature='Feixun-GM-Daily / local report v1 / 16-日报计划.ps1'
$exe=Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "J:\斐讯\总经理驾驶舱\15-生成日报.ps1" -Scheduled'
$current=[Security.Principal.WindowsIdentity]::GetCurrent()
function Read-DailyTask {
    $all=@(Get-ScheduledTask -TaskPath '\' -ErrorAction Stop | Where-Object {$_.TaskName -eq $name})
    if($all.Count -gt 1){throw '同名冲突'}
    if($all.Count){return $all[0]}
}
function Test-DailyTask($Task){
    if(!$Task -or $Task.Description -cne $signature -or $Task.TaskPath -ne '\' -or @($Task.Actions).Count -ne 1 -or @($Task.Triggers).Count -ne 1){return $false}
    $a=$Task.Actions[0];$t=$Task.Triggers[0];$s=$Task.Settings;$p=$Task.Principal
    $owner=[string]$p.UserId
    if($owner -notmatch '^S-1-'){
        try{$owner=([Security.Principal.NTAccount]::new($owner)).Translate([Security.Principal.SecurityIdentifier]).Value}catch{return $false}
    }
    return ($owner -eq $current.User.Value -and [string]$p.LogonType -eq 'Interactive' -and [string]$p.RunLevel -eq 'Limited' -and
        $a.Execute -eq $exe -and $a.Arguments -ceq $arguments -and $a.WorkingDirectory -eq $base -and
        $t.CimClass.CimClassName -eq 'MSFT_TaskDailyTrigger' -and $t.DaysInterval -eq 1 -and $t.Enabled -and !$t.EndBoundary -and !$t.Repetition.Interval -and
        ([datetime]$t.StartBoundary).ToString('HH:mm:ss') -eq '08:30:00' -and $s.Enabled -and $s.StartWhenAvailable -and
        !$s.DisallowStartIfOnBatteries -and !$s.StopIfGoingOnBatteries -and [string]$s.MultipleInstances -eq 'IgnoreNew' -and
        [Xml.XmlConvert]::ToTimeSpan($s.ExecutionTimeLimit).TotalMinutes -eq 15)
}
function New-DailyTaskDefinition {
    $act=New-ScheduledTaskAction -Execute $exe -Argument $arguments -WorkingDirectory $base
    $tr=New-ScheduledTaskTrigger -Daily -At '08:30'
    $settings=New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    $user=New-ScheduledTaskPrincipal -UserId $current.User.Value -LogonType Interactive -RunLevel Limited
    New-ScheduledTask -Action $act -Trigger $tr -Principal $user -Settings $settings -Description $signature
}
$task=Read-DailyTask
if($Status){
    $report=[ordered]@{task=$name;exists=[bool]$task;matched=(Test-DailyTask $task)}
    if($task){
        $info=Get-ScheduledTaskInfo -TaskName $name -TaskPath '\'
        $report.state=[string]$task.State;$report.next=$info.NextRunTime.ToString('s');$report.last=$info.LastRunTime.ToString('s');$report.result=$info.LastTaskResult
    }
    $report|ConvertTo-Json -Compress;exit 0
}
if($task -and !(Test-DailyTask $task)){throw '已有计划不符合本批定义，未执行'}
if(!$Apply){
    if(!$task -and !$Remove -and !$RunNow){$null=New-DailyTaskDefinition}
    "preview name=$name exists=$([bool]$task) daily=08:30 interactive limited timeout=15m remove=$([bool]$Remove) runNow=$([bool]$RunNow)";exit 0
}
if($PSScriptRoot -cne $base){throw '只允许正式目录管理计划'}
if($Remove){
    if($task){
        if($task.State -eq 'Running' -or !(Test-DailyTask (Read-DailyTask))){throw '运行中或状态改变'}
        Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false
        if(Read-DailyTask){throw '计划仍存在'}
    }
    'removed or absent';exit 0
}
foreach($f in @($base,"$base\15-生成日报.ps1","$base\03-刷新.ps1")){
    if((Get-Item -Force -LiteralPath $f).Attributes -band [IO.FileAttributes]::ReparsePoint){throw '间接路径'}
}
if($RunNow){
    if(!$task -or $task.State -ne 'Ready' -or !(Test-DailyTask (Read-DailyTask))){throw '计划尚未就绪'}
    Start-ScheduledTask -TaskName $name -TaskPath '\';'started';exit 0
}
if(!$task){
    $def=New-DailyTaskDefinition
    Register-ScheduledTask -TaskName $name -TaskPath '\' -InputObject $def | Out-Null
}
if(!(Test-DailyTask (Read-DailyTask))){throw '注册后配置待核'}
"verified name=$name reused=$([bool]$task) daily=08:30"
