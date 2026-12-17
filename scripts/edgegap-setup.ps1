<#
Sets up the Edgegap side of a game that uses this SDK, through the Edgegap API (no dashboard needed):
  registry -> short-lived credentials -> docker push -> app + version -> matchmaker and/or server browser
  (create from a committed config, start, print URL + token).

  $env:EDGEGAP_API_TOKEN = "token <your API token>"     # dashboard: User Settings > Tokens
  ./scripts/edgegap-setup.ps1 -App my-game -Image my-game-server:local
  ./scripts/edgegap-setup.ps1 -App my-game -Tag 20261217-1200 -Only matchmaker   # version pushed by Tools > Edgegap

Options:
  -App <name>              Edgegap application, default: my-game
  -Image <local image>     push it and create the app version (omit to skip the push)
  -Tag <tag>               image tag and version name, default: UTC YYYYMMDD-HHMM
  -Name <name>             matchmaker instance name, default: the app name (reused when it exists)
  -Port <port>             game port (UDP), default: 7777
  -Cpu <units> -Memory <MB>   default: 1024 / 2048
  -MmConfig <file>         default: HostProject/matchmaker-config.json
  -ServerBrowser           also create a server browser (<name>-sb) from -SbConfig
  -SbConfig <file>         default: HostProject/server-browser-config.json
  -Only registry|matchmaker|server-browser
  -Delete                  stop and delete the matchmaker (and the server browser with -ServerBrowser)
URLs and tokens are printed only, never written to files.
#>
param(
  [string]$App = $(if ($env:EDGEGAP_APP) { $env:EDGEGAP_APP } else { 'my-game' }),
  [string]$Image = '',
  [string]$Tag = $(if ($env:EDGEGAP_TAG) { $env:EDGEGAP_TAG } else { (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmm') }),
  [string]$Name = '',
  [int]$Port = 7777,
  [int]$Cpu = 1024,
  [int]$Memory = 2048,
  [string]$MmConfig = (Join-Path (Split-Path -Parent $PSScriptRoot) 'HostProject/matchmaker-config.json'),
  [string]$SbConfig = (Join-Path (Split-Path -Parent $PSScriptRoot) 'HostProject/server-browser-config.json'),
  [switch]$ServerBrowser,
  [ValidateSet('all', 'registry', 'matchmaker', 'server-browser')][string]$Only = 'all',
  [switch]$Delete
)
$ErrorActionPreference = 'Stop'
if (-not $env:EDGEGAP_API_TOKEN) { throw 'Set EDGEGAP_API_TOKEN (dashboard: User Settings > Tokens).' }
$auth = $env:EDGEGAP_API_TOKEN
if ($auth -notmatch '^(token|Bearer) ') { $auth = "token $auth" }
$Api = if ($env:EDGEGAP_API_URL) { $env:EDGEGAP_API_URL } else { 'https://api.edgegap.com' }
if (-not $Name) { $Name = $App }
if ($Only -eq 'server-browser') { $ServerBrowser = $true }
$MmVersion = '3.3.3'; $SbVersion = '1.3.1'

function Call($Method, $Path, $Body = $null, [int[]]$Ok = @()) {
  $req = @{ Method = $Method; Uri = "$Api$Path"; Headers = @{ authorization = $auth }; UseBasicParsing = $true }
  if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 20 -Compress); $req.ContentType = 'application/json' }
  $code = 0; $text = ''
  try { $r = Invoke-WebRequest @req; $code = [int]$r.StatusCode; $text = [string]$r.Content }
  catch {
    if ($_.Exception.Response) {
      $code = [int]$_.Exception.Response.StatusCode
      $text = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message }
              else { try { (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch { '' } }
    } else { throw "$Method $Path -> $($_.Exception.Message)" }
  }
  if ($code -ge 400 -and $Ok -notcontains $code) { throw "$Method $Path -> $code $($text.Substring(0, [Math]::Min(400, $text.Length)))" }
  [pscustomobject]@{ Status = $code; Json = $(if ($text) { $text | ConvertFrom-Json } else { $null }) }
}

function Setup-Registry {
  $reg = (Call POST '/v3/container-registry').Json
  $regHost = if ($reg.registry_host) { $reg.registry_host } else { 'registry.edgegap.com' }
  Write-Host "Registry: $regHost/$($reg.project)"
  $icon = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='
  Call POST '/v1/app' @{ name = $App; is_active = $true; image = $icon } @(409) | Out-Null
  Write-Host "App: $App"
  if (-not $Image) { Write-Host 'No -Image: registry and app are ready (push from Tools > Edgegap > Build and Push, or run again with -Image).'; return }
  $cred = (Call POST '/v3/container-registry/short-lived-credentials' @{ label = 'edgegap-setup' }).Json
  $remote = "$regHost/$($reg.project)/${App}:$Tag"
  try {
    docker tag $Image $remote; if ($LASTEXITCODE) { throw 'docker tag failed' }
    for ($i = 1; ; $i++) { # new credentials can take a few seconds to be accepted
      $cred.secret | docker login $regHost --username $cred.username --password-stdin
      docker push $remote
      if ($LASTEXITCODE -eq 0) { break }
      if ($i -ge 4) { throw 'docker push failed' }
      Start-Sleep 5
    }
  } finally {
    Call DELETE "/v3/container-registry/short-lived-credentials/$($cred.id)" $null @(404) | Out-Null
    docker logout $regHost *> $null
  }
  $tagOnly = @{ docker_tag = $Tag; docker_image = "$($reg.project)/$App" }
  $upd = Call PATCH "/v1/app/$App/version/$Tag" $tagOnly @(404)
  if ($upd.Status -eq 404) {
    $body = @{
      name = $Tag; is_active = $true; docker_repository = $regHost; registry_profile = 'Edgegap'
      req_cpu = $Cpu; req_memory = $Memory; req_video = 0; max_duration = 60; termination_grace_period_seconds = 5
      ports = @(@{ port = $Port; protocol = 'UDP'; to_check = $false; tls_upgrade = $false; name = 'gameport' })
    } + $tagOnly
    Call POST "/v1/app/$App/version" $body | Out-Null
  }
  Write-Host "Version: $App/$Tag (gameport $Port/UDP)"
}

# Finds the instance by name (or creates it), starts it and returns its /access answer.
function Setup-Instance($Kind, $InstName, $Config, $Version) {
  $base = "/v3/managed-services/$Kind/instances"
  $inst = (Call GET "${base}?limit=100").Json.data | Where-Object { $_.name -eq $InstName } | Select-Object -First 1
  if ($Delete) {
    if (-not $inst) { Write-Host "$Kind '$InstName' not found"; return $null }
    if ($inst.status -ne 'stopped') {
      Call POST "$base/$($inst.id)/stop" $null @(409) | Out-Null
      for ($i = 0; $i -lt 60; $i++) { if ((Call GET "$base/$($inst.id)").Json.status -eq 'stopped') { break }; Start-Sleep 5 }
    }
    Call DELETE "$base/$($inst.id)" | Out-Null
    Write-Host "$Kind '$InstName' deleted"; return $null
  }
  if (-not $inst) {
    $inst = (Call POST $base @{ name = $InstName; description = 'Edgegap SDK for Unreal Engine'; config = $Config; tier = 'free'; location = $null; service_version = $Version }).Json
    Write-Host "$Kind '$InstName' created"
  } else { Write-Host "$Kind '$InstName' reused (update its config with PATCH, or delete it with -Delete)" }
  if ($inst.status -ne 'running') { Call POST "$base/$($inst.id)/start" $null @(409) | Out-Null }
  for ($i = 0; $i -lt 60; $i++) {
    $a = Call GET "$base/$($inst.id)/access" $null @(404, 409)
    if ($a.Status -eq 200 -and $a.Json.url) { $a.Json | Add-Member -NotePropertyName id -NotePropertyValue $inst.id -Force; return $a.Json }
    Start-Sleep 5
  }
  throw "$Kind '$InstName' did not start in time."
}

function Setup-Matchmaker {
  $config = Get-Content $MmConfig -Raw | ConvertFrom-Json
  $config.PSObject.Properties.Remove('version') # the service version is set on the instance
  foreach ($p in $config.profiles.PSObject.Properties) { $p.Value.application.name = $App; $p.Value.application.version = $Tag }
  $access = Setup-Instance 'matchmaking' $Name $config $MmVersion
  if (-not $access) { return }
  Write-Host ''
  Write-Host "Matchmaker URL:   $($access.url)"
  Write-Host "Matchmaker token: $($access.token)"
  Write-Host 'Put them in Project Settings > Plugins > Edgegap (Matchmaker Url / Token), or EDGEGAP_MM_URL / EDGEGAP_MM_TOKEN.'
  Write-Host "Profiles as nodes: python generator/generate.py --service matchmaker --spec $($access.url) --out Plugin/EdgegapSDK/Source"
  Write-Host 'Free-tier instances stop after 3 hours; run this script again to start it again.'
}

function Setup-ServerBrowser {
  $config = Get-Content $SbConfig -Raw | ConvertFrom-Json
  $access = Setup-Instance 'server-browser' "$Name-sb" $config $SbVersion
  if (-not $access) { return }
  Write-Host ''
  Write-Host "Server browser URL:          $($access.url)"
  Write-Host "Server browser client token: $($access.client_token)"
  Write-Host "Server browser server token: $($access.server_token)"
  Write-Host 'Clients: Project Settings > Plugins > Edgegap (Server Browser Url / Client Token). Servers: EDGEGAP_SB_SERVER_TOKEN on the app version.'
  Write-Host "Typed calls: Invoke-WebRequest $Api/v3/managed-services/server-browser/instances/$($access.id)/openapi -Headers @{ authorization = `$env:EDGEGAP_API_TOKEN } -OutFile server-browser.json"
  Write-Host '             python generator/generate.py --service serverbrowser --spec server-browser.json --out Plugin/EdgegapSDK/Source'
}

switch ($Only) {
  'registry' { Setup-Registry }
  'matchmaker' { Setup-Matchmaker }
  'server-browser' { Setup-ServerBrowser }
  default {
    if (-not $Delete) { Setup-Registry }
    Setup-Matchmaker
    if ($ServerBrowser) { Setup-ServerBrowser }
  }
}
