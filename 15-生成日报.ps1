#Requires -Version 5.1
[CmdletBinding()]
param([switch]$Scheduled,[switch]$Check,[switch]$Offline)
$ErrorActionPreference='Stop'
if($Scheduled -and ($Check -or $Offline)){throw '计划只允许现场采集'}
$options=@{}
if($Check){$options.Check=$true}
if($Offline){$options.Offline=$true}
if($Scheduled){$options.Scheduled=$true}
& "$PSScriptRoot\03-刷新.ps1" @options
exit $LASTEXITCODE
