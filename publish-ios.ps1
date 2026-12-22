#Requires -Version 5.1
<#
.SYNOPSIS
  把 CI 构建出来的 IPA 直接发布到面板，App 内「检查更新」立刻能看到。

.DESCRIPTION
  做三件事：
    1. 用 gh 下载指定（或最近一次成功）构建的 artifact
    2. 传到服务器 面板目录/ios/latest.ipa
    3. 调 POST /api/ios/release 登记版本、md5、大小、更新说明

  这样「改代码 → push → 跑完 → 一键发布」，手机打开面板 /install 直接装，
  不用再去 GitHub 翻 artifact。

.EXAMPLE
  .\publish-ios.ps1                 # 最近一次成功的构建
  .\publish-ios.ps1 -RunId 51046890989
  .\publish-ios.ps1 -Notes "修了温度读数映射"
#>
param(
  [string]$RunId,
  [string]$Notes,
  [switch]$KeepArtifact
)

$ErrorActionPreference = 'Stop'
$Repo = 'E:\code\smsforwarder-web-control'
$Server = 'root@192.168.1.9'
$HostKey = 'SHA256:zhHC6yFPLOB6X7peIkhoEsDSXOJBXjtAIfzNqZRn4hg'
$Password = 'qty8520123'
$RemoteDir = '/www/wwwroot/smsf.xiaoyyua.top/smsforwarder-panel-deploy/ios'
$Panel = 'https://smsf.xiaoyyua.top'
$BotSecret = 'gagsegsdaw4124fqr'

$Pscp = 'C:\Program Files\PuTTY\pscp.exe'
$Plink = 'C:\Program Files\PuTTY\plink.exe'

Push-Location $Repo
try {
  # 1) 定位构建
  if (-not $RunId) {
    $RunId = (gh run list --workflow 'Build IPA' --status success --limit 1 --json databaseId --jq '.[0].databaseId')
    if (-not $RunId) { throw '没有成功的构建记录，先 push 触发一次构建' }
  }
  Write-Host "使用构建 #$RunId" -ForegroundColor Cyan

  $outDir = Join-Path $Repo "dist-pub"
  if (Test-Path $outDir) { Remove-Item $outDir -Recurse -Force }
  gh run download $RunId -D $outDir

  $ipa = Get-ChildItem $outDir -Recurse -Filter '*.ipa' | Select-Object -First 1
  if (-not $ipa) { throw "构建 #$RunId 里没有 ipa 文件" }

  # 2) 取版本号
  $yml = Get-Content (Join-Path $Repo 'ios\project.yml') -Raw
  $ver = [regex]::Match($yml, 'MARKETING_VERSION:\s*"([^"]+)"').Groups[1].Value
  $build = [regex]::Match($yml, 'CURRENT_PROJECT_VERSION:\s*"([^"]+)"').Groups[1].Value
  if (-not $Notes) {
    $Notes = (git log -1 --pretty=%s)
  }
  Write-Host "版本 $ver($build)  $([math]::Round($ipa.Length/1MB,2)) MB" -ForegroundColor Cyan

  # 3) 上传到服务器
  & $Pscp -batch -hostkey $HostKey -pw $Password $ipa.FullName "${Server}:$RemoteDir/latest.ipa" | Out-Null
  & $Plink -batch -hostkey $HostKey -pw $Password $Server "chmod 644 $RemoteDir/latest.ipa && ls -l $RemoteDir/latest.ipa" 2>&1 | Out-Null

  # 4) 登记发布
  $body = @{ version = $ver; build = [int]$build; notes = $Notes; file = 'latest.ipa' } | ConvertTo-Json
  $resp = Invoke-RestMethod -Uri "$Panel/api/ios/release" -Method Post `
    -Headers @{ 'X-Bot-Secret' = $BotSecret } -ContentType 'application/json' -Body $body
  Write-Host ($resp | ConvertTo-Json -Compress) -ForegroundColor Green

  if (-not $KeepArtifact) { Remove-Item $outDir -Recurse -Force }

  Write-Host ""
  Write-Host "安装页： $Panel/install" -ForegroundColor Yellow
  Write-Host "直链：   $Panel/iosfiles/latest.ipa" -ForegroundColor Yellow
}
finally {
  Pop-Location
}
