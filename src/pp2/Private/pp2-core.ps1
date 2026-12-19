Set-StrictMode -Version Latest

function Get-Pp2Root {
  <#
  .SYNOPSIS
    Resolve the pp2 state root at call time.

  .DESCRIPTION
    Read per invocation instead of at import time so that changing PP2_HOME
    takes effect without re-importing the module.
  #>
  if ($env:PP2_HOME) { return $env:PP2_HOME }
  return (Join-Path $HOME '.pp2')
}

function Initialize-Pp2Context {
  param([Parameter(Mandatory = $true)][string]$ScriptRoot)

  $script:Root = $ScriptRoot
  $script:ModuleRoot = Split-Path -Parent $PSScriptRoot
  $script:ConfigPath = Join-Path $script:Root 'services.json'
  $script:RunDir = Join-Path $script:Root 'run'
  $script:LogDir = Join-Path $script:Root 'logs'
  $script:StartupTaskBaseName = 'pp2 Startup'
  $script:ConfigLoaded = $false
  $script:Config = $null

  New-Item -ItemType Directory -Force -Path $script:RunDir, $script:LogDir | Out-Null
}

function Read-Pp2Config {
  <#
  .SYNOPSIS
    Load and normalize services.json into $script:Config.

  .DESCRIPTION
    Creates a default config when absent, rejects malformed JSON with an
    actionable message, and guarantees the 'settings'/'services' sections
    exist as PSCustomObject so property access is safe under StrictMode.
  #>
  $Path = $script:ConfigPath

  if (-not (Test-Path $Path)) {
    Set-Content -Path $Path -Value '{"settings":{},"services":{}}' -Encoding UTF8
  }

  $Raw = Get-Content $Path -Raw -ErrorAction Stop
  if ([string]::IsNullOrWhiteSpace($Raw)) { $Raw = '{"settings":{},"services":{}}' }

  try {
    $script:Config = $Raw | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    throw "Invalid JSON in '$Path': $($_.Exception.Message)"
  }

  if ($null -eq $script:Config) { $script:Config = [PSCustomObject]@{} }

  foreach ($Section in @('settings', 'services')) {
    $Value = $script:Config.PSObject.Properties[$Section]
    if ($Value -and $Value.Value -is [PSCustomObject]) { continue }
    $script:Config | Add-Member -MemberType NoteProperty -Name $Section -Value ([PSCustomObject]@{}) -Force
  }

  $script:ConfigLoaded = $true
}

function Initialize-Pp2Config {
  if (-not $script:ConfigLoaded) { Read-Pp2Config }
}

function Get-Setting([string]$Name, $Default) {
  Initialize-Pp2Config
  $Settings = $script:Config.settings
  $Property = $Settings.PSObject.Properties[$Name]
  if ($Property) { return $Property.Value }
  return $Default
}

function Test-EnabledService([string]$ServiceName) {
  $Service = Get-ServiceConfig $ServiceName
  return (Get-ServiceProperty $Service 'enable' $true) -eq $true
}

function Get-ServiceNames([string[]]$Name = @('all')) {
  Initialize-Pp2Config
  $ServicesObj = $script:Config.services

  $RequestedNames = @($Name | Where-Object { $_ -ne 'all' })
  if ($RequestedNames.Count -eq 0) {
    if ($null -eq $ServicesObj) { return @() }
    $Props = $ServicesObj.PSObject.Properties
    if ($null -eq $Props) { return @() }
    $PropCount = @($Props).Count
    if ($PropCount -eq 0) { return @() }
    return @($Props.Name | Where-Object { Test-EnabledService $_ })
  }
  
  foreach ($ServiceName in $RequestedNames) {
    if ($null -eq $ServicesObj -or $null -eq $ServicesObj.PSObject.Properties[$ServiceName]) { 
      throw "Unknown service: $ServiceName" 
    }
    if (-not (Test-EnabledService $ServiceName)) {
      throw "Service is disabled: $ServiceName"
    }
  }
  return $RequestedNames
}

function Get-ServiceConfig([string]$ServiceName) {
  Initialize-Pp2Config
  $Property = $script:Config.services.PSObject.Properties[$ServiceName]
  if (-not $Property) { throw "Unknown service: $ServiceName" }
  return $Property.Value
}

function Get-ServiceProperty($Service, [string]$PropertyName, $Default = $null) {
  if ($null -eq $Service) { return $Default }
  $Property = $Service.PSObject.Properties[$PropertyName]
  if ($Property) { return $Property.Value }
  return $Default
}

function Save-Pp2Config {
  <#
  .SYNOPSIS
    Write $script:Config back to services.json.

  .DESCRIPTION
    Writes through a temporary file and then moves it into place, so an
    interrupted save leaves the previous config intact rather than a truncated
    one. The move is atomic on the same volume, which the temp file guarantees.

    -Depth is passed explicitly and generously: ConvertTo-Json defaults to 2,
    which silently truncates a nested object such as env or settings into the
    string "System.Collections.Specialized.OrderedDictionary" and would corrupt
    the user's config on the first edit.

    NoNewline keeps the trailing newline off, matching how the file is written
    on creation; Set-Content -Encoding UTF8 is BOM-less on PowerShell 7, which
    is what a hand-edited services.json looks like.
  #>
  $Json = $script:Config | ConvertTo-Json -Depth 32
  $Temp = "$($script:ConfigPath).tmp"
  Set-Content -Path $Temp -Value $Json -Encoding UTF8 -NoNewline
  Move-Item -Path $Temp -Destination $script:ConfigPath -Force
}

function Test-ServiceDefinition {
  <#
  .SYNOPSIS
    Validate a service definition before it is written to disk.

  .DESCRIPTION
    Editing the config persists whatever it is given, so a typo that pp2 start
    would have caught on the next run would instead sit in services.json until
    then. Catch it at the point of the edit, where the user still has the
    command in front of them.

    Every problem is collected and returned rather than thrown on the first, so
    one call tells the user everything that is wrong. dependsOn is checked
    against the services currently in the config, which is what the edit will
    leave behind in every case but a rename.
  #>
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)]$Service
  )

  $Errors = @()

  if (-not (Get-ServiceProperty $Service 'command')) {
    $Errors += "'command' is required"
  }

  if ((Get-ServiceProperty $Service 'ephemeral' $false) -eq $true -and
      -not (Get-ServiceProperty $Service 'shutdownCommand')) {
    $Errors += "'shutdownCommand' is required when 'ephemeral' is true"
  }

  foreach ($Port in @(Get-ServiceProperty $Service 'ports' @()) | Where-Object { $_ }) {
    $Parsed = 0
    if (-not [int]::TryParse([string]$Port, [ref]$Parsed) -or $Parsed -lt 1 -or $Parsed -gt 65535) {
      $Errors += "'ports' entry '$Port' is not a port number (1-65535)"
    }
  }

  # .Name belongs on each property object, not on the collection: under
  # StrictMode a PSMemberInfoCollection has no Name member and reading it throws.
  $KnownName = @($script:Config.services.PSObject.Properties | ForEach-Object { $_.Name })

  foreach ($Dependency in @(Get-ServiceProperty $Service 'dependsOn' @()) | Where-Object { $_ }) {
    if ($Dependency -eq $Name) { $Errors += "'dependsOn' cannot reference the service itself"; continue }
    if ($Dependency -notin $KnownName) { $Errors += "'dependsOn' references unknown service '$Dependency'" }
  }

  return $Errors
}

function Assert-ServiceName {
  <#
  .SYNOPSIS
    Reject a service name that pp2 cannot represent on disk.

  .DESCRIPTION
    A service name becomes a filename in run/ and logs/ (<name>.pid,
    <name>.out.log), and the watchdog rebuilds its restart command by quoting
    the name into a PowerShell string literal. Restricting the character set
    keeps both of those safe without escaping gymnastics.
  #>
  param([Parameter(Mandatory)][string]$Name)

  if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
    throw "Invalid service name '$Name': use letters, digits, dot, underscore or dash, starting with a letter or digit."
  }
}

function Get-ServiceFieldType {
  <#
  .SYNOPSIS
    The JSON type a service field is expected to hold.

  .DESCRIPTION
    `pp2 set` takes its value from the command line, where everything is a
    string. Without this the first edit would turn a numeric port into "3000"
    and a boolean into "true", and the config would hold strings where the rest
    of pp2 compares against $true or casts to [int].

    An unknown field is typed as 'any' rather than rejected: pp2 ignores
    fields it does not know, and refusing to set one would block forward
    compatibility with a hand-written config.
  #>
  param([Parameter(Mandatory)][string]$FieldName)

  switch ($FieldName) {
    'arguments' { return 'array' }
    'ports' { return 'intarray' }
    'dependsOn' { return 'stringarray' }
    'shutdownArguments' { return 'array' }
    'env' { return 'object' }
    'shell' { return 'bool' }
    'ephemeral' { return 'bool' }
    'autoRestart' { return 'bool' }
    'elevated' { return 'bool' }
    'inheritEnv' { return 'bool' }
    'enable' { return 'bool' }
    'maxRetries' { return 'int' }
    'command' { return 'string' }
    'displayName' { return 'string' }
    'description' { return 'string' }
    'workingDirectory' { return 'string' }
    'shutdownCommand' { return 'string' }
    'legacyProcessName' { return 'string' }
    default { return 'any' }
  }
}

function ConvertTo-FieldValue {
  <#
  .SYNOPSIS
    Coerce a command-line value into the JSON type a service field expects.

  .DESCRIPTION
    Arrays accept either a JSON array or a comma-separated list, because
    `pp2 set web ports 3000,3001` is what a PowerShell user types while
    `pp2 set web arguments '["-y","http-server"]'` is what survives quoting.
  #>
  param(
    [Parameter(Mandatory)][string]$FieldName,
    [AllowNull()]$Value
  )

  $Type = Get-ServiceFieldType $FieldName
  # A plain assignment, not an if-expression: the latter unrolls a one-element
  # array, so passing @('a') through here would arrive as the string 'a'.
  $Raw = $Value
  if ($Value -is [string]) { $Raw = $Value.Trim() }

  switch ($Type) {
    'bool' {
      if ($Raw -is [bool]) { return $Raw }
      $Text = ([string]$Raw).ToLowerInvariant()
      if ($Text -in @('true', '$true', '1', 'yes', 'on')) { return $true }
      if ($Text -in @('false', '$false', '0', 'no', 'off')) { return $false }
      throw "'$FieldName' expects true or false, got '$Value'"
    }
    'int' {
      $Parsed = 0
      if (-not [int]::TryParse([string]$Raw, [ref]$Parsed)) { throw "'$FieldName' expects a number, got '$Value'" }
      return $Parsed
    }
    'intarray' {
      $Items = if ($Raw -is [string] -and $Raw.TrimStart().StartsWith('[')) {
        try { @($Raw | ConvertFrom-Json) } catch { throw "'$FieldName' is not a valid JSON array: $($_.Exception.Message)" }
      }
      else { @($Raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }) }

      # The leading comma is load-bearing: returning the array directly unrolls
      # a single element, and `pp2 set web ports 8080` would write 8080 rather
      # than [8080] -- a scalar where every other writer puts an array.
      return , @($Items | ForEach-Object {
          $Parsed = 0
          if (-not [int]::TryParse([string]$_, [ref]$Parsed)) { throw "'$FieldName' expects port numbers, got '$_'" }
          $Parsed
        })
    }
    'stringarray' {
      if ($Raw -is [string] -and $Raw.TrimStart().StartsWith('[')) {
        try { return , @($Raw | ConvertFrom-Json) } catch { throw "'$FieldName' is not a valid JSON array: $($_.Exception.Message)" }
      }
      return , @($Raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }
    'array' {
      if ($Raw -is [string] -and $Raw.TrimStart().StartsWith('[')) {
        try { return , @($Raw | ConvertFrom-Json) } catch { throw "'$FieldName' is not a valid JSON array: $($_.Exception.Message)" }
      }
      return , @($Raw -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
    }
    'object' {
      if ($Raw -is [hashtable]) { return $Raw }
      try { return ($Raw | ConvertFrom-Json -ErrorAction Stop) }
      catch { throw "'$FieldName' expects a JSON object, e.g. '{`"PORT`":3000}', got '$Value'" }
    }
    'string' { return [string]$Raw }
    default {
      # Unknown field: take the JSON reading when it parses, so a hand-added
      # array or object field stays structured instead of becoming a string.
      try { return ($Raw | ConvertFrom-Json -ErrorAction Stop) }
      catch { return $Raw }
    }
  }
}

function Test-ServiceRunning([string]$ServiceName) {
  if ($script:Config.services.PSObject.Properties[$ServiceName]) {
    if (Get-RecordedProcess $ServiceName) { return $true }
  }
  # A service removed from the config no longer has a name to look up, but its
  # PID file is still on disk; treat that as running so the caller warns.
  return (Test-Path (Get-PidPath $ServiceName))
}

function Assert-SafeToEdit([string]$ServiceName, [bool]$Force, [string]$Operation) {
  <#
  .SYNOPSIS
    Refuse to rewrite the definition of a running service without confirmation.

  .DESCRIPTION
    Editing a running service's config does not change the process that is
    already up: the launch script resolved command/arguments/env when it
    started. Saying so is more useful than silently accepting an edit that
    appears to do nothing until the next restart.
  #>
  if ($Force -or -not (Test-ServiceRunning $ServiceName)) { return }

  Write-Host "WARNING: $ServiceName is running; $Operation only changes the stored config."
  Write-Host "         The running process keeps its current settings until you restart it."
  if ((Read-Host 'Continue? [y/N]') -ne 'y') { throw "Cancelled: $ServiceName is running (pass -Force to skip this prompt)" }
}

function Invoke-RestartIfRequested {
  <#
  .SYNOPSIS
    Restart the given services, but only when the user asked for it.

  .DESCRIPTION
    Relying on the switch's default rather than its value means a caller that
    never bound -Restart cannot enable it by passing anything non-empty.
  #>
  param([string[]]$ServiceName, [switch]$Restart)

  if (-not $Restart.IsPresent -or -not $ServiceName) { return }
  foreach ($Name in $ServiceName) {
    if (Get-RecordedProcess $Name) { Stop-Many @($Name) }
  }
  Start-WatchdogIfNeeded @($ServiceName)
  Start-Many @($ServiceName) $true
}

function Add-ServiceConfig {
  param(
    [Parameter(Mandatory)][string]$ServiceName,
    [Parameter(Mandatory)][hashtable]$Field,
    [bool]$Force,
    [bool]$Restart = $false
  )

  Initialize-Pp2Config

  $Existing = $script:Config.services.PSObject.Properties[$ServiceName]
  if ($Existing -and -not $Force) {
    throw "Service '$ServiceName' already exists (pass -Force to overwrite it)"
  }
  if ($Existing) { Assert-SafeToEdit $ServiceName $Force 'overwriting it' }

  # Built as a PSCustomObject, not left as the caller's hashtable: every reader
  # in pp2 goes through Get-ServiceProperty, which walks PSObject.Properties
  # and finds nothing on a hashtable.
  $NewService = [pscustomobject]$Field
  foreach ($Key in $Field.Keys) {
    $Value = $Field[$Key]
    if ($Value -is [hashtable] -or $Value -is [System.Collections.Specialized.OrderedDictionary]) {
      $NewService.($Key) = [pscustomobject]$Value
    }
  }

  # @() is load-bearing: Test-ServiceDefinition returns a scalar when there is
  # exactly one problem, and .Count on a string throws under StrictMode.
  $Errors = @(Test-ServiceDefinition $ServiceName $NewService)
  if ($Errors.Count -gt 0) { throw "Invalid service '$ServiceName': $($Errors -join '; ')" }

  $script:Config.services | Add-Member -MemberType NoteProperty -Name $ServiceName `
    -Value $NewService -Force
  Save-Pp2Config

  $Action = if ($Existing) { 'updated' } else { 'added' }
  Write-Host "$Action service $ServiceName"
  Invoke-RestartIfRequested @($ServiceName) -Restart:$Restart
}

function Set-ServiceConfigField {
  param(
    [Parameter(Mandatory)][string]$ServiceName,
    [Parameter(Mandatory)][string]$FieldName,
    [Parameter(Mandatory)][AllowNull()]$Value,
    [bool]$Force,
    [bool]$Restart = $false
  )

  Initialize-Pp2Config
  $Service = Get-ServiceConfig $ServiceName

  $FieldType = Get-ServiceFieldType $FieldName
  if ($FieldType -eq 'any' -and -not $Force) {
    throw "Unknown field '$FieldName' for service '$ServiceName' (pass -Force to set it anyway)"
  }

  $Coerced = ConvertTo-FieldValue $FieldName $Value

  Assert-SafeToEdit $ServiceName $Force "$FieldName changed"

  $Current = $Service.PSObject.Properties[$FieldName]
  # Assigning an if-expression unrolls a one-element array, so `ports = @(8080)`
  # would come back as the scalar 8080 and print as such. Reading through a
  # plain assignment keeps the shape.
  $OldValue = $null
  if ($Current) { $OldValue = $Current.Value }

  # Copy the definition as a PSCustomObject so the validator can read it the
  # same way it reads a service from the config.
  $Pending = [pscustomobject]@{}
  foreach ($Property in $Service.PSObject.Properties) {
    $Pending | Add-Member -MemberType NoteProperty -Name $Property.Name -Value $Property.Value
  }
  $Pending | Add-Member -MemberType NoteProperty -Name $FieldName -Value $Coerced -Force

  $Errors = @(Test-ServiceDefinition $ServiceName $Pending)
  if ($Errors.Count -gt 0) { throw "Invalid value for '$FieldName': $($Errors -join '; ')" }

  $Service | Add-Member -MemberType NoteProperty -Name $FieldName -Value $Coerced -Force
  Save-Pp2Config

  # Rendered through ConvertTo-Json rather than string interpolation so an
  # array field shows as [9090] instead of the PowerShell-default "9090".
  $Old = if ($null -eq $OldValue) { '(not set)' } else { ConvertTo-Json -InputObject $OldValue -Compress -Depth 32 }
  $New = ConvertTo-Json -InputObject $Coerced -Compress -Depth 32
  Write-Host "set $ServiceName.$FieldName = $New (was $Old)"
  Invoke-RestartIfRequested @($ServiceName) -Restart:$Restart
}

function Remove-ServiceConfig {
  param(
    [Parameter(Mandatory)][string[]]$ServiceName,
    [switch]$Purge,
    [bool]$Force,
    [bool]$Restart = $false
  )

  Initialize-Pp2Config

  $ToRemove = @()
  foreach ($Name in $ServiceName) {
    if (-not $script:Config.services.PSObject.Properties[$Name]) {
      Write-Warning "Unknown service: $Name (skipped)"
      continue
    }
    $ToRemove += $Name
  }
  if ($ToRemove.Count -eq 0) { throw 'No services were removed' }

  $Running = @($ToRemove | Where-Object { Get-RecordedProcess $_ })
  if ($Running.Count -gt 0 -and -not $Force) {
    Write-Host "WARNING: these services are running and will be stopped: $($Running -join ', ')"
    if ((Read-Host 'Continue? [y/N]') -ne 'y') { throw 'Cancelled (pass -Force to skip this prompt)' }
  }
  foreach ($Name in $Running) { Stop-Many @($Name) }

  # Stop the services a removed one depends on? No: dependencies are a start
  # ordering, not ownership. Only the named services go.
  foreach ($Name in $ToRemove) {
    $script:Config.services.PSObject.Properties.Remove($Name) | Out-Null
    if ($Purge) {
      Remove-ServiceState $Name
      Remove-Item (Get-OutLog $Name), (Get-ErrLog $Name) -ErrorAction SilentlyContinue
    }
  }
  Save-Pp2Config

  # Dependents of a removed service can no longer start; point at them now
  # rather than letting `pp2 start` fail later with a bare "Unknown service".
  $Orphans = @()
  foreach ($Property in $script:Config.services.PSObject.Properties) {
    $DependsOn = @(Get-ServiceProperty $Property.Value 'dependsOn' @()) | Where-Object { $_ }
    foreach ($Name in $ToRemove) {
      if ($Name -in $DependsOn) { $Orphans += "$($Property.Name) -> $Name" }
    }
  }
  if ($Orphans.Count -gt 0) {
    Write-Warning "these services still depend on what was removed: $($Orphans -join ', ')"
  }

  Write-Host "removed service(s): $($ToRemove -join ', ')$(if ($Purge) { ' (state and logs purged)' })"
}

function Open-ConfigFile {
  <#
  .SYNOPSIS
    Open the services.json config file in default editor
  #>
  $Editor = $env:EDITOR
  if (-not $Editor) {
    $Editor = (Get-Command code, code.cmd, notepad.exe -ErrorAction SilentlyContinue).Source |
      Select-Object -First 1
  }
  
  if (-not $Editor) {
    Write-Host "No editor found. Set EDITOR env var or install VS Code."
    Write-Host "Config path: $script:ConfigPath"
    return
  }

  Write-Host "Opening config: $script:ConfigPath"
  & $Editor $script:ConfigPath
}

function Test-IsElevated {
  $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $Principal = [Security.Principal.WindowsPrincipal]::new($Identity)
  return $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PwshPath {
  $Pwsh = (Get-Command pwsh.exe -ErrorAction SilentlyContinue).Source
  if ($Pwsh) { return $Pwsh }
  $Pwsh = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
  if ($Pwsh) { return $Pwsh }
  throw "PowerShell executable not found. Ensure PowerShell 7+ is installed."
}

function Get-StatePath([string]$ServiceName, [string]$Kind) { Join-Path $RunDir "$ServiceName.$Kind" }
function Get-PidPath([string]$ServiceName) { Get-StatePath $ServiceName 'pid' }
function Get-ElevatedPath([string]$ServiceName) { Get-StatePath $ServiceName 'elevated' }
function Get-RetryPath([string]$ServiceName) { Get-StatePath $ServiceName 'retry' }
function Get-HealthyPath([string]$ServiceName) { Get-StatePath $ServiceName 'healthy' }
function Get-OutLog([string]$ServiceName) { Join-Path $LogDir "$ServiceName.out.log" }
function Get-ErrLog([string]$ServiceName) { Join-Path $LogDir "$ServiceName.err.log" }

function Remove-ServiceState([string]$ServiceName) {
  'pid', 'elevated', 'retry', 'healthy' | ForEach-Object {
    Remove-Item (Get-StatePath $ServiceName $_) -ErrorAction SilentlyContinue
  }
}

function Get-RecordedProcess([string]$ServiceName) {
  $PidPath = Get-PidPath $ServiceName
  if (-not (Test-Path $PidPath)) { return $null }

  $PidContent = (Get-Content $PidPath -Raw).Trim()
  
  # Handle ephemeral services (launcher pattern)
  if ($PidContent -eq 'ephemeral') {
    return 'ephemeral'
  }

  $RecordedPid = 0
  if (-not [int]::TryParse($PidContent, [ref]$RecordedPid)) {
    Remove-ServiceState $ServiceName
    return $null
  }

  return Get-Process -Id $RecordedPid -ErrorAction SilentlyContinue
}

function Format-Duration([TimeSpan]$Duration) {
  # Parentheses matter: without them the cast binds to the whole argument
  # array, and "{0}m {1}s" -f [int]$A, [int]$B rounds both values together.
  $Days = [int]$Duration.Days
  $Hours = [int]$Duration.Hours
  $Minutes = [int]$Duration.Minutes
  $Seconds = [int]$Duration.Seconds
  $TotalHours = [int][Math]::Floor($Duration.TotalHours)
  $TotalMinutes = [int][Math]::Floor($Duration.TotalMinutes)

  if ($Duration.TotalDays -ge 1) { return "${Days}d ${Hours}h" }
  if ($Duration.TotalHours -ge 1) { return "${TotalHours}h ${Minutes}m" }
  return "${TotalMinutes}m ${Seconds}s"
}

function Get-ServiceUptime([string]$ServiceName, $Process) {
  $PidPath = Get-PidPath $ServiceName
  if (-not $Process -or -not (Test-Path $PidPath)) { return '-' }
  return Format-Duration ((Get-Date) - (Get-Item $PidPath).LastWriteTime)
}

function Reset-RetryState([string]$ServiceName) {
  Remove-Item (Get-RetryPath $ServiceName) -ErrorAction SilentlyContinue
}

function Get-LaunchLogLength([string]$ServiceName) {
  $Path = Get-OutLog $ServiceName
  if (-not (Test-Path $Path)) { return 0 }
  return (Get-Item $Path).Length
}

function Wait-ServiceStartup {
  <#
  .SYNOPSIS
    Decide whether a just-launched service is actually up.

  .DESCRIPTION
    The tracked PID is the launch script, which has to boot PowerShell before
    running anything, so on a cold start nothing observable happens for several
    seconds. A fixed wait either reports success for a service that dies
    immediately, or slows every healthy start.

    Wait for the launch script's banner (it appends the command it is about to
    run) and then poll for the child to either still be running or to have
    crashed. A service that runs the command and stays up will keep its
    process alive past the polling deadline; one that errors out (mistyped
    binary, bad arguments) will return to "process not found" within a second
    or two. The timeout caps the worst case, so a healthy but slow service
    falls through to "running" rather than hanging the user.

    Returns $true when the process exited (start failed).
  #>
  param([string]$ServiceName, [int]$ProcessId)

  $TimeoutMs = [int](Get-Setting 'startupVerifyWait' 20000)
  $StartLog = Get-LaunchLogLength $ServiceName
  $Deadline = (Get-Date).AddMilliseconds($TimeoutMs)
  $BannerSeen = $false
  $SettleDeadline = $null

  while ($true) {
    $Alive = [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
    $HasBanner = (Get-LaunchLogLength $ServiceName) -gt $StartLog

    if (-not $Alive) { return $true }
    if ($HasBanner -and -not $BannerSeen) {
      # The launch script has finished booting and is running the user's
      # command. Give it a brief moment to crash (e.g. bad binary) before
      # declaring the service healthy.
      $BannerSeen = $true
      $SettleDeadline = (Get-Date).AddMilliseconds(3000)
    }
    if ($BannerSeen -and (Get-Date) -ge $SettleDeadline) { return $false }
    if ((Get-Date) -ge $Deadline) { return $false }

    Start-Sleep -Milliseconds 100
  }
}

function Test-ServiceStability([string]$ServiceName) {
  <#
  .SYNOPSIS
    Track how long the watchdog has observed a service alive.

  .DESCRIPTION
    Returns $true once the service has been seen alive continuously for at
    least healthCheckGrace seconds, which is the signal that its crash history
    can be forgotten. The timer is anchored on the first healthy observation
    rather than the PID file timestamp: a launched process may still be
    starting up (or have silently died) while its PID file already looks old.
  #>
  $HealthyPath = Get-HealthyPath $ServiceName
  $Grace = [int](Get-Setting 'healthCheckGrace' 30)
  $Now = [DateTime]::UtcNow

  if (-not (Test-Path $HealthyPath)) {
    Set-Content -Path $HealthyPath -Value $Now.ToString('o') -NoNewline
    return $false
  }

  $Since = [DateTime]::Parse(
    (Get-Content $HealthyPath -Raw).Trim(),
    [Globalization.CultureInfo]::InvariantCulture,
    [Globalization.DateTimeStyles]::RoundtripKind)
  return ($Now - $Since).TotalSeconds -ge $Grace
}

function Clear-ServiceStability([string]$ServiceName) {
  Remove-Item (Get-HealthyPath $ServiceName) -ErrorAction SilentlyContinue
}

function Test-Port([int]$Port, [int]$TimeoutMs) {
  if (-not $TimeoutMs) { $TimeoutMs = [int](Get-Setting 'portCheckTimeout' 200) }
  $Client = [System.Net.Sockets.TcpClient]::new()
  try {
    $ConnectTask = $Client.ConnectAsync('127.0.0.1', $Port)
    if ($ConnectTask.Wait($TimeoutMs)) { return $Client.Connected }
    return $false
  }
  finally { $Client.Dispose() }
}

function Get-ProcessByPort([int]$Port) {
  if (-not $IsWindows) { return $null }
  $Conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($Conn) { return [int]$Conn.OwningProcess }
  return $null
}

function Get-ProcessStats([System.Diagnostics.Process]$Process) {
  if (-not $Process) { return @{ CPU = '-'; Memory = '-' } }
  try {
    return @{
      CPU = "$($Process.CPU.ToString('F1')) s"
      Memory = "$([math]::Round($Process.WorkingSet64 / 1MB, 1).ToString('F1')) MB"
    }
  }
  catch { return @{ CPU = '-'; Memory = '-' } }
}

function Invoke-ElevatedPwsh([string]$Command) {
  $SudoPath = (Get-Command sudo.exe -ErrorAction SilentlyContinue).Source
  if (-not $SudoPath) { throw 'sudo not available' }

  $Encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
  & $SudoPath pwsh -NoProfile -EncodedCommand $Encoded 2>&1 | Out-Null
}

function ConvertTo-PwshLiteral([string]$Value) {
  return "'$($Value -replace "'", "''")'"
}

function Stop-ProcessTree([int]$ProcessId, [switch]$Elevated) {
  if ($Elevated -and -not (Test-IsElevated)) {
    Invoke-ElevatedPwsh "taskkill.exe /PID $ProcessId /T /F | Out-Null"
    return
  }

  & taskkill.exe /PID $ProcessId /T /F 2>&1 | Out-Null
}

function Invoke-ShutdownCommand([string]$ServiceName, [pscustomobject]$Service, [bool]$IsElevated) {
  $ShutdownCommand = Get-ServiceProperty $Service 'shutdownCommand'
  if (-not $ShutdownCommand) { return }

  $Command = [string]$ShutdownCommand
  $Arguments = @(Get-ServiceProperty $Service 'shutdownArguments' @()) | Where-Object { $_ }

  if ($IsElevated -and -not (Test-IsElevated)) {
    $LiteralArgs = ($Arguments | ForEach-Object { ConvertTo-PwshLiteral ([string]$_) }) -join ', '
    Invoke-ElevatedPwsh "& $(ConvertTo-PwshLiteral $Command) @($LiteralArgs) | Out-Null"
    return
  }

  & $Command @Arguments 2>&1 | Out-Null
}

function Test-Dependencies([string]$ServiceName) {
  $Service = Get-ServiceConfig $ServiceName
  foreach ($Dep in @(Get-ServiceProperty $Service 'dependsOn' @()) | Where-Object { $_ }) {
    if (-not (Get-RecordedProcess $Dep)) {
      Write-Host "dependency $Dep not running, cannot start $ServiceName"
      return $false
    }

    foreach ($Port in @(Get-ServiceProperty (Get-ServiceConfig $Dep) 'ports' @()) | Where-Object { $_ }) {
      if (-not (Test-Port $Port)) {
        Write-Host "dependency $Dep port $Port not ready"
        return $false
      }
    }
  }
  return $true
}

function Get-DependencyLayers([string[]]$ServiceNames, [switch]$Reverse) {
  <#
  .SYNOPSIS
    Group services into dependency layers for parallel execution
    
  .DESCRIPTION
    Returns array of layers (each layer is array of service names).
    For start: layer 0 = no dependencies, layer 1 = depends on layer 0, etc.
    For stop: reverse order (dependents first, then dependencies)
    
  .PARAMETER Reverse
    If true, returns layers in reverse order (for stop: dependents first)
  #>
  $ServiceNames = @($ServiceNames)  # Ensure array
  $IsReverse = $Reverse.IsPresent
  if ($ServiceNames.Count -eq 0) { return @() }
  # Comma keeps the single service wrapped in its layer; without it the caller
  # receives a bare string and indexing yields characters, not services.
  if ($ServiceNames.Count -eq 1) { return , @($ServiceNames) }

  $DependsOn = @{}  # Service -> its dependencies
  $DependentsOf = @{}  # Service -> services that depend on it
  
  # Initialize maps
  foreach ($ServiceName in $ServiceNames) {
    $DependsOn[$ServiceName] = @()
    $DependentsOf[$ServiceName] = @()
  }
  
  # Build dependency graph
  foreach ($ServiceName in $ServiceNames) {
    $Service = Get-ServiceConfig $ServiceName
    foreach ($Dep in @(Get-ServiceProperty $Service 'dependsOn' @()) | Where-Object { $_ }) {
      if ($Dep -in $ServiceNames) {
        $DependsOn[$ServiceName] += $Dep
        $DependentsOf[$Dep] += $ServiceName
      }
    }
  }

  # Build layers by repeatedly taking every service whose prerequisites are
  # already placed. Each pass peels off at least one service, so independent
  # services land in the same layer rather than one per pass.
  $Layers = @()
  $Remaining = @($ServiceNames)

  while ($Remaining.Count -gt 0) {
    $Layer = @()
    foreach ($ServiceName in @($Remaining)) {
      if ($IsReverse) {
        $Unresolved = @(@($DependentsOf[$ServiceName]) | Where-Object { $_ -in $Remaining })
      } else {
        $Unresolved = @(@($DependsOn[$ServiceName]) | Where-Object { $_ -in $Remaining })
      }
      if ($Unresolved.Count -eq 0) { $Layer += $ServiceName }
    }

    if ($Layer.Count -eq 0) {
      Write-Warning "Circular dependency detected among: $($Remaining -join ', ')"
      $Layers += , @($Remaining)
      break
    }

    # The comma is load-bearing: it appends the layer as a single element.
    # Without it the layer is flattened into $Layers and every caller loses the
    # grouping, turning parallel start/stop into one service at a time.
    $Layers += , $Layer
    $Remaining = @($Remaining | Where-Object { $_ -notin $Layer })
  }

  # Same reason one level up: returning $Layers directly would unroll a
  # single-layer result into a flat list of service names.
  return , $Layers
}

function Get-StopOrder([string[]]$ServiceNames) {
  # Legacy function - returns flat array for compatibility
  $Layers = Get-DependencyLayers $ServiceNames -Reverse
  return $Layers | ForEach-Object { $_ }  # Flatten
}

function Stop-One([string]$ServiceName) {
  $Service = Get-ServiceConfig $ServiceName
  # Drop the service from the watchdog's set first: the watchdog checks on an
  # interval, and a stop recorded after it looked would be undone by the
  # restart it scheduled.
  Stop-Watching @($ServiceName)
  $ProcessOrEphemeral = Get-RecordedProcess $ServiceName
  
  # Handle ephemeral services
  if ($ProcessOrEphemeral -eq 'ephemeral') {
    if (-not (Get-ServiceProperty $Service 'shutdownCommand')) {
      Write-Host "ERROR: ephemeral service $ServiceName requires shutdownCommand"
      return
    }
    
    Write-Host "stopping $ServiceName (ephemeral)..."
    $IsElevated = Test-Path (Get-ElevatedPath $ServiceName)
    Invoke-ShutdownCommand $ServiceName $Service $IsElevated
    Remove-ServiceState $ServiceName
    Write-Host "stopped $ServiceName"
    return
  }
  
  # Handle normal services
  $Process = $ProcessOrEphemeral
  if (-not $Process) {
    Remove-ServiceState $ServiceName
    Write-Host "$ServiceName already stopped"
    return
  }

  Write-Host "stopping $ServiceName..."
  $IsElevated = Test-Path (Get-ElevatedPath $ServiceName)

  if (Get-ServiceProperty $Service 'shutdownCommand') {
    Write-Host "executing shutdown command for $ServiceName..."
    Invoke-ShutdownCommand $ServiceName $Service $IsElevated
    $ShutdownWait = [int](Get-Setting 'shutdownWaitDelay' 2000)
    Start-Sleep -Milliseconds $ShutdownWait
    $ShutdownTimeout = [int](Get-Setting 'shutdownTimeout' 5000)
    $Process.WaitForExit($ShutdownTimeout)
  }

  if (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue) {
    Stop-ProcessTree $Process.Id -Elevated:$IsElevated
  }

  Remove-ServiceState $ServiceName
  Write-Host "stopped $ServiceName"
}

function Test-ThreadJobAvailable {
  <#
  .SYNOPSIS
    Whether Start-ThreadJob can be used for parallel start/stop.

  .DESCRIPTION
    ThreadJob is an optimisation, not a requirement: without it, services in
    the same dependency layer start and stop one after another instead of
    concurrently. It ships with PowerShell itself, under the name
    Microsoft.PowerShell.ThreadJob as of 7.6 and ThreadJob before that, so
    this is normally true.

    The module deliberately does not declare ThreadJob in RequiredModules:
    on PowerShell 7.6+ the bundled copy collides with a per-user install of
    the same module, and Install-Module refuses with "commands are already
    available on this system... use -AllowClobber". Requiring it would make
    the documented install command fail for every new user.
  #>
  if (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue) { return $true }
  foreach ($Name in @('Microsoft.PowerShell.ThreadJob', 'ThreadJob')) {
    if (Get-Module -ListAvailable -Name $Name -ErrorAction SilentlyContinue) {
      try { Import-Module $Name -ErrorAction Stop; return [bool](Get-Command Start-ThreadJob -ErrorAction SilentlyContinue) }
      catch { continue }
    }
  }
  return $false
}

function Invoke-ServiceBatch {
  <#
  .SYNOPSIS
    Run one action over several services, in parallel when ThreadJob is present.

  .DESCRIPTION
    Serialises a module-internal command so it can run in a fresh thread: the
    worker needs the module root, state root and config path, because a new
    ThreadJob runspace starts with none of this module's script-scope state.

    Return values of the invoked command are discarded: Start-One reports
    success as a Boolean, which would otherwise surface as stray "True" lines
    in `pp2 start all`. Failures are already reported by the command itself.
  #>
  param(
    [Parameter(Mandatory)][string[]]$ServiceName,
    [Parameter(Mandatory)][string]$Command,
    [Parameter(Mandatory)][hashtable]$Argument
  )

  if ($ServiceName.Count -le 1 -or -not (Test-ThreadJobAvailable)) {
    foreach ($Name in $ServiceName) { & $Command $Name @Argument | Out-Null }
    return
  }

  $ModuleRoot = $script:ModuleRoot
  $Root = $script:Root
  $ConfigPath = $script:ConfigPath

  $Jobs = $ServiceName | ForEach-Object {
    Start-ThreadJob -ScriptBlock {
      param($ServiceName, $Command, $Argument, $ModuleRoot, $Root, $ConfigPath)
      $script:ModuleRoot = $ModuleRoot
      $script:Root = $Root
      $script:ConfigPath = $ConfigPath
      $script:RunDir = Join-Path $Root 'run'
      $script:LogDir = Join-Path $Root 'logs'
      . (Join-Path $ModuleRoot 'Private\pp2-core.ps1')
      Read-Pp2Config
      # Suppress the worker's return value: Start-One reports success as a
      # Boolean, which would otherwise arrive as stray "True" output.
      & $Command $ServiceName @Argument | Out-Null
    } -ArgumentList $_, $Command, $Argument, $ModuleRoot, $Root, $ConfigPath
  }
  $Jobs | Wait-Job | Receive-Job | Out-Null
  $Jobs | Remove-Job
}

function Stop-Many([string[]]$ServiceNames) {
  $ServiceNames = @($ServiceNames)  # Ensure array
  $Layers = Get-DependencyLayers $ServiceNames -Reverse
  foreach ($Layer in $Layers) {
    Invoke-ServiceBatch -ServiceName @($Layer) -Command 'Stop-One' -Argument @{}
  }
}

function Get-WatchdogMutexName {
  <#
  .SYNOPSIS
    Name of the mutex that serialises watchdog process management.

  .DESCRIPTION
    A scheduled task and an interactive `pp2 start` can run at the same time
    (two per-service logon tasks always do). Without a lock both read the old
    PID, both start a watchdog and both write run/watchdog.pid.new, so one
    deletes the temp file under the other -- the "Move-Item ... does not
    exist" failure -- and a starter can read the PID its own new watchdog just
    wrote as the "old" PID, killing the watchdog it was starting.

    Local\ scopes the mutex to this logon session. pp2 run from another
    session (SSH, a Windows service) is not serialised with it; Global\ needs
    a privilege a normal user does not have.
  #>
  $Path = [IO.Path]::GetFullPath($RunDir).TrimEnd('\', '/').ToLowerInvariant()
  $Sha = [Security.Cryptography.SHA256]::Create()
  try {
    $Hash = [BitConverter]::ToString(
      $Sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Path))).Replace('-', '')
  }
  finally { $Sha.Dispose() }
  return "Local\pp2-watchdog-$($Hash.Substring(0, 16))"
}

function Enter-WatchdogLock {
  $Mutex = [System.Threading.Mutex]::new($false, (Get-WatchdogMutexName))
  $Acquired = $false
  try { $Acquired = $Mutex.WaitOne(120000) }
  catch [System.Threading.AbandonedMutexException] { $Acquired = $true }

  if (-not $Acquired) {
    $Mutex.Dispose()
    throw 'Timed out waiting for another pp2 operation on the watchdog'
  }
  return $Mutex
}

function Exit-WatchdogLock([System.Threading.Mutex]$Mutex) {
  try { $Mutex.ReleaseMutex() } finally { $Mutex.Dispose() }
}

function Read-WatchdogPid {
  $WatchPidPath = Join-Path $RunDir 'watchdog.pid'
  if (-not (Test-Path $WatchPidPath)) { return $null }

  $Value = 0
  $Text = Get-Content $WatchPidPath -Raw -ErrorAction SilentlyContinue
  if ($Text -and [int]::TryParse($Text.Trim(), [ref]$Value) -and $Value -gt 0) { return $Value }
  return $null
}

function Test-WatchdogProcess([int]$ProcessId) {
  <#
  .SYNOPSIS
    Whether the PID belongs to a pp2 watchdog rather than a recycled PID.
  #>
  $Process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if (-not $Process -or $Process.ProcessName -notin @('pwsh', 'powershell')) { return $false }

  # CommandLine is unreadable (null) for a watchdog started from an elevated
  # shell when we are not elevated. Fall back to the PowerShell process name
  # there: refusing to manage the real watchdog is worse than the small
  # chance that a recycled PID is another pwsh process.
  $Info = $null
  try { $Info = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop }
  catch { return $true }
  if (-not $Info) { return $false }
  if (-not $Info.CommandLine) { return $true }
  return [bool]($Info.CommandLine -match 'pp2-watchdog\.ps1')
}

function Stop-WatchdogProcessById([int]$WatchPid) {
  & taskkill.exe /PID $WatchPid /F 2>&1 | Out-Null
  $Deadline = (Get-Date).AddSeconds(5)
  while ((Get-Date) -lt $Deadline) {
    if (-not (Get-Process -Id $WatchPid -ErrorAction SilentlyContinue)) { return }
    Start-Sleep -Milliseconds 100
  }
  throw "Failed to stop watchdog pid=$WatchPid. If it was started from an elevated shell, run pp2 from an elevated shell."
}

function Stop-Watchdog {
  $Lock = Enter-WatchdogLock
  try {
    $WatchPidPath = Join-Path $RunDir 'watchdog.pid'
    $WatchPid = Read-WatchdogPid
    if (-not $WatchPid) {
      if (Test-Path $WatchPidPath) { Remove-Item $WatchPidPath -ErrorAction SilentlyContinue }
      Write-Host 'watchdog not running'
      return
    }
    if (-not (Test-WatchdogProcess $WatchPid)) {
      Remove-Item $WatchPidPath -ErrorAction SilentlyContinue
      Write-Host "watchdog not running (removed stale PID file; pid=$WatchPid is not a watchdog)"
      return
    }

    Stop-WatchdogProcessById $WatchPid
    Remove-Item $WatchPidPath -ErrorAction SilentlyContinue
    Write-Host "stopped watchdog pid=$WatchPid"
  }
  finally {
    Exit-WatchdogLock $Lock
  }
}

function Get-WatchedServices {
  <#
  .SYNOPSIS
    The services the running watchdog is responsible for.

  .DESCRIPTION
    pp2 records the set when it starts the watchdog. Without it the watchdog
    watched every autoRestart service in the config, so a PID file left behind
    by a service that was running before the machine went down made the
    watchdog revive it at the next logon -- even when the logon task asked for
    one service only.
  #>
  $Path = Join-Path $RunDir 'watchdog.services'
  if (-not (Test-Path $Path)) { return @() }
  return @(Get-Content $Path | Where-Object { $_ })
}

function Set-WatchedServices([string[]]$Name) {
  # The watchdog reads this file without taking the lock. Replace it in one
  # move so a tick never sees a truncated, empty file and skips every service.
  $Path = Join-Path $RunDir 'watchdog.services'
  $TempPath = "$Path.$PID.tmp"
  Set-Content -Path $TempPath -Value ($Name | Sort-Object -Unique) -Encoding UTF8
  Move-Item -Path $TempPath -Destination $Path -Force
}

function Stop-Watching([string[]]$Name) {
  # A stopped service must not be resurrected by a watchdog that is still
  # running for the others.
  $Lock = Enter-WatchdogLock
  try {
    $Path = Join-Path $RunDir 'watchdog.services'
    if (-not (Test-Path $Path)) { return }

    $Remaining = @(Get-Content $Path | Where-Object { $_ -and $_ -notin $Name })
    if ($Remaining.Count -eq 0) { Remove-Item $Path -ErrorAction SilentlyContinue }
    else { Set-WatchedServices $Remaining }
  }
  finally {
    Exit-WatchdogLock $Lock
  }
}

function Wait-WatchdogReady([System.Diagnostics.Process]$Process, [int]$TimeoutSeconds = 30) {
  <#
  .SYNOPSIS
    Wait until the watchdog has claimed watchdog.pid for itself.
  #>
  $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
  while ((Get-Date) -lt $Deadline) {
    if ((Read-WatchdogPid) -eq $Process.Id) { return $true }
    if (-not (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)) { return $false }
    Start-Sleep -Milliseconds 100
  }
  return $false
}

function Start-WatchdogProcess([int]$Interval, [switch]$ReplaceExisting, [string[]]$Services) {
  if (-not $Interval) { $Interval = [int](Get-Setting 'watchdogInterval' 60) }
  $WatchPidPath = Join-Path $RunDir 'watchdog.pid'
  $OldPid = $null
  $OldAlive = $false
  $Process = $null
  $Lock = Enter-WatchdogLock
  try {
    # Union with the current set: starting another service must not silently
    # drop the services the running watchdog already covers. A bare
    # `pp2 watchdog-start` names none, which means every autoRestart service.
    $Targets = if ($Services) {
      @($Services) + @(Get-WatchedServices)
    }
    else {
      Initialize-Pp2Config
      @($script:Config.services.PSObject.Properties.Name |
        Where-Object { Get-ServiceProperty (Get-ServiceConfig $_) 'autoRestart' $false })
    }
    Set-WatchedServices $Targets

    $OldPid = Read-WatchdogPid
    $OldAlive = $OldPid -and (Test-WatchdogProcess $OldPid)
    if ($OldPid -and -not $OldAlive) {
      # A stale PID file can name a process that now belongs to someone else.
      Remove-Item $WatchPidPath -ErrorAction SilentlyContinue
      $OldPid = $null
    }

    if (-not $ReplaceExisting -and $OldAlive) {
      Write-Host "watchdog already running pid=$OldPid"
      return
    }

    # Stop the old watchdog before starting the new one. Otherwise the new
    # watchdog writes its own PID to watchdog.pid while we are still reading
    # that file to find the old PID, and we kill the process we just started.
    if ($OldAlive) {
      Stop-WatchdogProcessById $OldPid
      Remove-Item $WatchPidPath -ErrorAction SilentlyContinue
    }

    $Process = Start-Process -FilePath (Get-PwshPath) -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $ModuleRoot 'lib/pp2-watchdog.ps1'), '-Interval', $Interval, '-Root', $Root, '-ConfigPath', $script:ConfigPath) -WindowStyle Hidden -RedirectStandardError (Join-Path $LogDir 'watchdog.err.log') -PassThru
  }
  finally {
    Exit-WatchdogLock $Lock
  }

  # The watchdog claims watchdog.pid itself under the same lock, so we must
  # release the lock before waiting for it to finish loading.
  $Ready = Wait-WatchdogReady $Process
  if (-not $Ready) {
    $Existing = Read-WatchdogPid
    if ($Existing -and $Existing -ne $Process.Id -and (Test-WatchdogProcess $Existing)) {
      # Another pp2 command won the race while our watchdog was loading.
      if (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue) {
        Stop-WatchdogProcessById $Process.Id
      }
      Write-Host "watchdog already running pid=$Existing"
      return
    }

    if (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue) {
      Stop-WatchdogProcessById $Process.Id
    }
    if ((Read-WatchdogPid) -eq $Process.Id) {
      Remove-Item $WatchPidPath -ErrorAction SilentlyContinue
    }
    Write-Host "WARNING: watchdog failed to start (see $(Join-Path $LogDir 'watchdog.err.log'))"
    return
  }

  if ($OldAlive) {
    Write-Host "restarted watchdog (old=$OldPid -> new=$($Process.Id))"
  }
  else {
    Write-Host "started watchdog pid=$($Process.Id)"
  }
}

function Start-WatchdogIfNeeded([string[]]$Name = @('all')) {
  $AutoRestart = @(Get-ServiceNames $Name |
    Where-Object { Get-ServiceProperty (Get-ServiceConfig $_) 'autoRestart' $false })
  if ($AutoRestart.Count -gt 0) { Start-WatchdogProcess -ReplaceExisting -Services $AutoRestart }
}

function Test-InteractiveConsole {
  <#
  .SYNOPSIS
    Whether a confirmation prompt can actually be answered.

  .DESCRIPTION
    A scheduled task runs pwsh hidden with no console attached. Read-Host does
    not fail there -- it blocks forever, which hangs the whole logon start. Ask
    the console a question only it can answer: WindowWidth throws when there is
    no console to ask.
  #>
  if (-not [Environment]::UserInteractive) { return $false }
  try { [void][Console]::WindowWidth } catch { return $false }
  return $true
}

function Stop-LegacyOwners([string]$ServiceName, [bool]$Force) {
  $Service = Get-ServiceConfig $ServiceName
  $Tracked = Get-RecordedProcess $ServiceName
  $OwnerPids = @{}

  foreach ($Port in @(Get-ServiceProperty $Service 'ports' @()) | Where-Object { $_ }) {
    foreach ($Connection in Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue) {
      $OwnerPids[[int]$Connection.OwningProcess] = "port $Port"
    }
  }

  $LegacyProcessName = Get-ServiceProperty $Service 'legacyProcessName'
  if ($LegacyProcessName) {
    Get-Process -Name $LegacyProcessName -ErrorAction SilentlyContinue | ForEach-Object {
      $OwnerPids[[int]$_.Id] = "process $LegacyProcessName"
    }
  }

  foreach ($OwnerPid in $OwnerPids.Keys) {
    if ($Tracked -and $Tracked.Id -eq $OwnerPid) { continue }
    $OwnerProcess = Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue
    if (-not $OwnerProcess) { continue }

    if (-not $Force) {
      Write-Host "WARNING: $($OwnerPids[$OwnerPid]) occupied by $($OwnerProcess.ProcessName) (pid=$OwnerPid)"
      if (-not (Test-InteractiveConsole)) {
        Write-Host "leaving it alone (no console to confirm; pass -Force to replace it)"
        continue
      }
      if ((Read-Host 'Kill it? [y/N]') -ne 'y') { continue }
    }

    Write-Host "stopping legacy owner for $ServiceName pid=$OwnerPid"
    Stop-ProcessTree $OwnerPid
  }
}

function Start-One([string]$ServiceName, [bool]$Force, [bool]$NoRetryReset = $false) {
  $ProcessOrEphemeral = Get-RecordedProcess $ServiceName
  if ($ProcessOrEphemeral) {
    Write-Host "$ServiceName already running"
    return $true
  }
  if (-not (Test-Dependencies $ServiceName)) { return $false }

  $Service = Get-ServiceConfig $ServiceName
  $IsEphemeral = (Get-ServiceProperty $Service 'ephemeral' $false) -eq $true
  
  # Validate ephemeral service configuration
  if ($IsEphemeral -and -not (Get-ServiceProperty $Service 'shutdownCommand')) {
    Write-Host "ERROR: ephemeral service $ServiceName requires shutdownCommand"
    return $false
  }
  
  $RequiresElevated = (Get-ServiceProperty $Service 'elevated' $false) -eq $true
  $CurrentlyElevated = Test-IsElevated
  if ($RequiresElevated -and -not $CurrentlyElevated) { Write-Host "WARNING: $ServiceName requires elevated privileges" }

  Stop-LegacyOwners $ServiceName $Force

  $StartArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $ModuleRoot 'lib/pp2-run-service.ps1'), '-Name', $ServiceName, '-Root', $Root)
  $OutLog = Get-OutLog $ServiceName
  $ErrLog = Get-ErrLog $ServiceName
  $ActualPid = $null

  if ($RequiresElevated -and -not $CurrentlyElevated) {
    Write-Host "starting $ServiceName with elevated privileges..."
    $TempPidFile = Join-Path $RunDir "$ServiceName.pid.tmp"
    $ScriptPath = Join-Path $RunDir "$ServiceName.start.ps1"
    $LiteralArgs = ($StartArgs | ForEach-Object { ConvertTo-PwshLiteral ([string]$_) }) -join ', '
    @"
`$Process = Start-Process -FilePath $(ConvertTo-PwshLiteral (Get-PwshPath)) -ArgumentList @($LiteralArgs) -WindowStyle Hidden -RedirectStandardOutput $(ConvertTo-PwshLiteral $OutLog) -RedirectStandardError $(ConvertTo-PwshLiteral $ErrLog) -PassThru
Set-Content -Path $(ConvertTo-PwshLiteral $TempPidFile) -Value `$Process.Id -NoNewline
"@ | Set-Content -Path $ScriptPath -Encoding UTF8

    try { Invoke-ElevatedPwsh "& $(ConvertTo-PwshLiteral $ScriptPath)" }
    finally { Remove-Item $ScriptPath -ErrorAction SilentlyContinue }

    for ($i = 0; $i -lt 5; $i++) {
      Start-Sleep -Seconds 1
      if (Test-Path $TempPidFile) {
        $ActualPid = [int](Get-Content $TempPidFile -Raw)
        Remove-Item $TempPidFile -ErrorAction SilentlyContinue
        break
      }
    }

    if (-not $ActualPid) {
      $Ports = @(Get-ServiceProperty $Service 'ports' @()) | Where-Object { $_ }
      if ($Ports.Count -gt 0) { $ActualPid = Get-ProcessByPort $Ports[0] }
    }

    if ($ActualPid) { Set-Content -Path (Get-ElevatedPath $ServiceName) -Value 'true' -NoNewline }
  }
  else {
    $Process = Start-Process -FilePath (Get-PwshPath) -ArgumentList $StartArgs -WindowStyle Hidden -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -PassThru
    $ActualPid = $Process.Id
    if ($CurrentlyElevated) { Set-Content -Path (Get-ElevatedPath $ServiceName) -Value 'true' -NoNewline }
  }

  if (-not $ActualPid) {
    Write-Host "ERROR: Failed to start $ServiceName (PID tracking failed)"
    return $false
  }

  # Ephemeral services: write 'ephemeral' marker instead of PID
  if ($IsEphemeral) {
    Set-Content -Path (Get-PidPath $ServiceName) -Value 'ephemeral' -NoNewline
    if (-not $NoRetryReset) { Remove-Item (Get-RetryPath $ServiceName) -ErrorAction SilentlyContinue }
    Write-Host "started $ServiceName (ephemeral mode)"
    return $true
  }

  # Normal services: write PID and verify the process actually stays alive.
  Set-Content -Path (Get-PidPath $ServiceName) -Value $ActualPid -NoNewline
  # The retry counter is deliberately preserved on watchdog-driven restarts
  # (NoRetryReset) so that maxRetries can actually be reached.
  if (-not $NoRetryReset) { Remove-Item (Get-RetryPath $ServiceName) -ErrorAction SilentlyContinue }
  $ExitedEarly = Wait-ServiceStartup $ServiceName $ActualPid

  if ($ExitedEarly) {
    Write-Host "WARNING: $ServiceName process (pid=$ActualPid) exited immediately"
    Remove-ServiceState $ServiceName
    return $false
  }

  Write-Host "started $ServiceName pid=$ActualPid"
  return $true
}

function Start-Many([string[]]$ServiceNames, [bool]$Force, [bool]$NoRetryReset = $false) {
  $ServiceNames = @($ServiceNames)  # Ensure array
  $Layers = Get-DependencyLayers $ServiceNames
  foreach ($Layer in $Layers) {
    Invoke-ServiceBatch -ServiceName @($Layer) -Command 'Start-One' `
      -Argument @{ Force = $Force; NoRetryReset = $NoRetryReset }
  }
}

function Set-DefaultDisplayProperty {
  <#
  .SYNOPSIS
    Give a status row a default table view without breaking the pipeline.

  .DESCRIPTION
    Piping to Format-Table inside the function would emit formatting records,
    so `pp2 status | Where-Object ...` and `ConvertTo-Json` would see objects
    that no longer carry the service properties. Declaring a display property
    set instead keeps the objects intact and still renders as a table.
  #>
  param(
    [Parameter(Mandatory)][psobject]$InputObject,
    [Parameter(Mandatory)][string[]]$Property
  )
  $Set = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $Property)
  $InputObject | Add-Member -MemberType MemberSet -Name PSStandardMembers `
    -Value ([System.Management.Automation.PSMemberInfo[]]@($Set)) -Force
  return $InputObject
}

function Show-ServiceConfig {
  <#
  .SYNOPSIS
    Print one service definition as an aligned field/value table.

  .DESCRIPTION
    ConvertTo-Json is the exact representation and is what -Format json
    returns, but for reading a single definition the JSON punctuation gets in
    the way. Values are rendered compactly so a nested env or arguments list
    stays on one line.
  #>
  param(
    [Parameter(Mandatory)][string]$ServiceName,
    [Parameter(Mandatory)]$Service
  )

  $Properties = @($Service.PSObject.Properties)
  if ($Properties.Count -eq 0) { Write-Host "$ServiceName has no fields"; return }

  $Width = ($Properties.Name | Measure-Object -Property Length -Maximum).Maximum
  foreach ($Property in $Properties) {
    $Value = $Property.Value
    # -InputObject, not a pipe: piping an array enumerates it, so a one-element
    # list would render as its bare element instead of [8080].
    $Text = if ($null -eq $Value) { '' }
    elseif ($Value -is [string]) { $Value }
    else { ConvertTo-Json -InputObject $Value -Compress -Depth 32 }
    Write-Host ("  {0,-$Width}  {1}" -f $Property.Name, $Text)
  }
}

function Show-Status([string[]]$Name = @('all'), [string]$Format = 'table') {
  $Rows = foreach ($ServiceName in Get-ServiceNames $Name) {
    $Service = Get-ServiceConfig $ServiceName
    $ProcessOrEphemeral = Get-RecordedProcess $ServiceName
    $IsEphemeral = $ProcessOrEphemeral -eq 'ephemeral'
    $Process = if ($IsEphemeral) { $null } else { $ProcessOrEphemeral }

    $Ports = @(Get-ServiceProperty $Service 'ports' @())
    $PortStatus = if ($Ports.Count -eq 0) { '-' } else { ($Ports | ForEach-Object { "$($_):$(if (Test-Port $_) { 'open' } else { 'closed' })" }) -join ', ' }
    $Stats = if ($IsEphemeral) { @{ CPU = '-'; Memory = '-' } } else { Get-ProcessStats $Process }

    # Uptime is derived from when pp2 recorded the PID, not the OS process
    # start time, so that PID reuse cannot produce a bogus duration.
    $Uptime = if ($IsEphemeral) { '-' } else { Get-ServiceUptime $ServiceName $Process }

    # Get retry count
    $RetryPath = Get-RetryPath $ServiceName
    $Retries = if (Test-Path $RetryPath) { [int](Get-Content $RetryPath -Raw) } else { 0 }
    $MaxRetries = [int](Get-ServiceProperty $Service 'maxRetries' 3)
    $RetryStatus = if ($Retries -gt 0) { "$Retries/$MaxRetries" } else { '-' }

    Set-DefaultDisplayProperty ([pscustomobject]@{
        Name = $ServiceName
        Status = if ($IsEphemeral) { 'Running (ephemeral)' } elseif ($Process) { 'Running' } else { 'Stopped' }
        Pid = if ($IsEphemeral) { '-' } elseif ($Process) { $Process.Id } else { '' }
        Uptime = $Uptime
        CPU = $Stats.CPU
        Memory = $Stats.Memory
        Ports = $PortStatus
        Retries = $RetryStatus
        AutoRestart = if (Get-ServiceProperty $Service 'autoRestart' $false) { 'yes' } else { 'no' }
        Description = Get-ServiceProperty $Service 'description' ''
      }) -Property @('Name', 'Status', 'Pid', 'Uptime', 'CPU', 'Memory', 'Ports', 'Retries', 'AutoRestart', 'Description')
  }

  if ($Format -eq 'json') { $Rows | ConvertTo-Json -Depth 2 }
  else { $Rows }
}

function Watch-Status([string[]]$Name, [string]$Format, [int]$Interval) {
  while ($true) {
    Clear-Host
    Write-Host "$(Get-Date -Format 'HH:mm:ss') Service Status (Ctrl+C to exit)"
    Show-Status $Name $Format
    Start-Sleep -Seconds $Interval
  }
}

function Show-Logs([string]$ServiceName, [int]$Tail, [bool]$WatchMode) {
  $WatchLogsPath = Join-Path $script:ModuleRoot 'lib/pp2-watch-logs.ps1'
  if ($WatchMode) { & $WatchLogsPath -ServiceName $ServiceName -LogDir $script:LogDir -Tail $Tail -Watch }
  else { & $WatchLogsPath -ServiceName $ServiceName -LogDir $script:LogDir -Tail $Tail }
}

function Show-Monit([string[]]$Name, [int]$Cols, [switch]$Interactive) {
  $ServicesToMonitor = Get-ServiceNames $Name
  if ($ServicesToMonitor.Count -eq 0) { Write-Host 'No services to monitor'; return }

  # Interactive service selection (only when no Name arg specified)
  if ($Interactive) {
    $allServices = $ServicesToMonitor
    if ($allServices.Count -eq 1) {
      Write-Host "Only one service available: $($allServices[0])"
    } else {
      $idx = 0
      $allServices | ForEach-Object { Write-Host "  [$($idx+1)] $_"; $idx++ }
      Write-Host ''
      $Selection = Read-Host "Select services (comma-separated numbers, or * for all)"
      if ($Selection -eq '*' -or [string]::IsNullOrWhiteSpace($Selection)) { $ServicesToMonitor = $allServices }
      else {
        $parsed = @()
        $invalid = @()
        foreach ($token in ($Selection -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })) {
          $num = 0
          if ([int]::TryParse($token, [ref]$num)) {
            if ($num -ge 1 -and $num -le $allServices.Count) { $parsed += $allServices[$num - 1] }
            else { $invalid += $token }
          } else { $invalid += $token }
        }
        if ($invalid.Count -gt 0) { Write-Host "Ignored invalid input: $($invalid -join ', ')" -ForegroundColor Yellow }
        $ServicesToMonitor = $parsed
        if ($ServicesToMonitor.Count -eq 0) { Write-Host 'No services selected'; return }
      }
    }
  }

  Show-MonitDashboard -Services $ServicesToMonitor -Cols $Cols
}

function Show-MonitDashboard {
  param(
    [Parameter(Mandatory)][string[]]$Services,
    [int]$Cols = 3
  )

  $LogDir = $script:LogDir
  $ServiceCount = $Services.Count
  $MaxCols = [Math]::Max(1, [Math]::Min($Cols, $ServiceCount))

  # Ctrl+C handler.
  #
  # Subscribed through the add_/remove_ accessors rather than the `+=` operator.
  # CancelKeyPress is a .NET event, and under Set-StrictMode -Version Latest
  # (set at the top of this file) PowerShell refuses to read an event as if it
  # were a property, so plain `[Console]::CancelKeyPress += $h` throws
  # PropertyNotFoundException. Calling the accessor is a method invocation and
  # is unaffected by strict mode.
  $script:monitExit = $false
  # $EventSource is part of the delegate signature and carries no information here.
  $cancelHandler = [ConsoleCancelEventHandler]{ param($EventSource, $CancelArgs) $CancelArgs.Cancel = $true; $script:monitExit = $true }
  [Console]::add_CancelKeyPress($cancelHandler)

  # Per-service state: file positions + circular buffer
  $state = @{}
  foreach ($svc in $Services) {
    $state[$svc] = @{
      outPos = 0; errPos = 0
      lines = [System.Collections.Generic.List[string]]::new()
      colors = [System.Collections.Generic.List[ConsoleColor]]::new()
    }
  }

  $origVis = try { [Console]::CursorVisible } catch { $true }
  $origBg = [Console]::BackgroundColor

  # The dashboard paints by absolute cursor positioning, which needs a real
  # console. With output redirected (| Out-File, a CI job, a scheduled task)
  # every SetCursorPosition throws, so say so once instead of dying mid-draw.
  $cursorUsable = $true
  try { [Console]::SetCursorPosition(0, 0) } catch { $cursorUsable = $false }

  try {
    if (-not $cursorUsable) {
      Write-Host "pp2 monit needs an interactive console; output is redirected." -ForegroundColor Yellow
      Write-Host "Run it directly in a terminal window." -ForegroundColor Yellow
      return
    }

    # Console cursor control is unavailable when the host has no console; the
    # dashboard still works, just without hiding the cursor.
    try { [Console]::CursorVisible = $false } catch { Write-Debug "monit: cannot hide cursor: $_" }
    Clear-Host

    while (-not $script:monitExit) {
      $w = [Console]::WindowWidth
      $h = [Console]::WindowHeight
      $rows = [Math]::Ceiling($ServiceCount / $MaxCols)
      $cellW = [Math]::Max(10, [Math]::Floor($w / $MaxCols))
      $cellH = [Math]::Max(2, [Math]::Floor(($h - 1) / $rows))
      $contentH = $cellH - 1

      # Read new log content for each service
      foreach ($svc in $Services) {
        $s = $state[$svc]

        foreach ($stream in @(
          @{ path = Join-Path $LogDir "$svc.out.log"; posRef = 'outPos'; color = [ConsoleColor]::Green },
          @{ path = Join-Path $LogDir "$svc.err.log"; posRef = 'errPos'; color = [ConsoleColor]::Yellow }
        )) {
          try {
            $fs = [System.IO.FileStream]::new($stream.path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $len = $fs.Length
            $pos = $s[$stream.posRef]
            if ($len -gt $pos) {
              $null = $fs.Seek($pos, [System.IO.SeekOrigin]::Begin)
              $reader = [System.IO.StreamReader]::new($fs)
              while (-not $reader.EndOfStream) {
                $line = $reader.ReadLine()
                $s.lines.Add($line)
                $s.colors.Add($stream.color)
              }
              $s[$stream.posRef] = $fs.Position
              $reader.Close()
            } elseif ($len -lt $pos) {
              $s[$stream.posRef] = 0
              $fs.Close()
            } else {
              $fs.Close()
            }
          } catch {
            # A log file that does not exist yet is normal for a service that
            # has never produced output; anything else is worth surfacing.
            if ($_.Exception -isnot [System.IO.FileNotFoundException]) {
              Write-Debug "monit read $($stream.path): $_"
            }
          }
        }

        # Trim buffer to avoid unbounded growth
        if ($s.lines.Count -gt 1000) {
          $s.lines.RemoveRange(0, $s.lines.Count - 1000)
          $s.colors.RemoveRange(0, $s.colors.Count - 1000)
        }
      }

      # Draw grid (iterate full rows×cols to clean unused cells)
      for ($ri = 0; $ri -lt $rows; $ri++) {
        for ($ci = 0; $ci -lt $MaxCols; $ci++) {
          $i = $ri * $MaxCols + $ci
          $svc = if ($i -lt $ServiceCount) { $Services[$i] } else { $null }
          $x = $ci * $cellW
          $y = $ri * $cellH

          # Header
          [Console]::SetCursorPosition($x, $y)
          if ($svc) {
            $header = " $svc "
            $header = $header.PadRight($cellW - 1, '─')
            if ($header.Length -gt $cellW) { $header = $header.Substring(0, $cellW) }
            [Console]::ForegroundColor = 'Cyan'
            [Console]::BackgroundColor = 'DarkBlue'
          } else {
            $header = ''.PadRight($cellW)
            [Console]::ForegroundColor = 'DarkGray'
            [Console]::BackgroundColor = $origBg
          }
          [Console]::Write($header)
          [Console]::BackgroundColor = $origBg

          # Content
          $s = if ($svc) { $state[$svc] } else { $null }
          $bufCount = if ($s) { $s.lines.Count } else { 0 }
          $startIdx = [Math]::Max(0, $bufCount - $contentH)

          for ($li = 0; $li -lt $contentH; $li++) {
            [Console]::SetCursorPosition($x, $y + 1 + $li)
            $bi = $startIdx + $li
            if ($s -and $bi -lt $bufCount) {
              $text = $s.lines[$bi]
              if ($text.Length -gt $cellW) { $text = $text.Substring(0, $cellW - 1) + '…' }
              [Console]::ForegroundColor = $s.colors[$bi]
              [Console]::Write($text.PadRight($cellW))
            } else {
              [Console]::Write(''.PadRight($cellW))
            }
          }
        }
      }

      # Status bar
      [Console]::SetCursorPosition(0, $h - 1)
      [Console]::ForegroundColor = 'DarkGray'
      $status = " pp2-monit | $ServiceCount services | Ctrl+C to exit ".PadRight($w, '─')
      if ($status.Length -gt $w) { $status = $status.Substring(0, $w) }
      [Console]::Write($status)

      Start-Sleep -Milliseconds 200
    }
  }
  finally {
    [Console]::remove_CancelKeyPress($cancelHandler)
    try { [Console]::CursorVisible = $origVis } catch { Write-Debug "monit: cannot restore cursor: $_" }
    try { [Console]::ResetColor() } catch { Write-Debug "monit: cannot reset color: $_" }
    Write-Host "pp2-monit: exited" -ForegroundColor DarkGray
    if ($cursorUsable) {
      Start-Sleep -Milliseconds 200
      Clear-Host
    }
  }
}

function Show-WatchdogStatus {
  $WatchPidPath = Join-Path $RunDir 'watchdog.pid'
  if (-not (Test-Path $WatchPidPath)) { Write-Host 'watchdog not running'; return }

  $WatchPid = Read-WatchdogPid
  if ($WatchPid -and (Test-WatchdogProcess $WatchPid)) { Write-Host "watchdog running pid=$WatchPid" }
  else { Write-Host 'watchdog not running (stale PID file)' }
}

function Get-StartupServiceNames {
  <#
  .SYNOPSIS
    Normalize the service list a startup task should start.

  .DESCRIPTION
    An empty list means every service, which is what the CLI default ('all')
    supplies. The result is sorted so that registering the same set in a
    different order reuses the same task instead of creating a second one.
  #>
  param([string[]]$Name = @('all'))

  return @($Name |
    ForEach-Object { "$_" -split ',' } |
    ForEach-Object { $_.Trim() } |
    Where-Object { $_ -and $_ -ne 'all' } |
    Sort-Object -Unique)
}

function Get-StartupTaskBaseName {
  # Set by Initialize-Pp2Context on every pp2 invocation. The fallback keeps
  # the pure naming helpers usable on their own (unit tests, helper scripts
  # that dot-source this file without going through the CLI), and covers the
  # watchdog's ThreadJob runspaces, which copy a hand-picked set of variables.
  $Value = Get-Variable -Scope Script -Name StartupTaskBaseName -ValueOnly -ErrorAction SilentlyContinue
  if ($Value) { return $Value }
  return 'pp2 Startup'
}

function Get-StartupTaskName {
  param([string[]]$Name = @('all'))

  $BaseName = Get-StartupTaskBaseName
  $Requested = @(Get-StartupServiceNames $Name)
  if ($Requested.Count -eq 0) { return $BaseName }
  return "$BaseName ($($Requested -join ','))"
}

function New-StartupTaskAction {
  <#
  .SYNOPSIS
    Build the logon action that runs pp2 for the requested services.

  .DESCRIPTION
    The module is imported by name rather than by manifest path so the task
    keeps working after pp2 is upgraded to a new version directory. That only
    holds when the current module sits on PSModulePath, which Install-StartupTask
    checks before registering anything.
  #>
  param(
    [Parameter(Mandatory)][string]$ModuleName,
    [Parameter(Mandatory)][string]$StateRoot,
    [string[]]$Name = @('all'),
    [string]$ConfigPath
  )

  $Requested = @(Get-StartupServiceNames $Name)
  if ($Requested.Count -eq 0) {
    $StartTarget = 'all'
  }
  else {
    $StartTarget = '@(' + (($Requested | ForEach-Object { ConvertTo-PwshLiteral $_ }) -join ', ') + ')'
  }

  # Only pass -Config when it differs from the default file under PP2_HOME;
  # otherwise the task is tied to whatever path this shell happened to use.
  $DefaultConfig = Join-Path $StateRoot 'services.json'
  $UsesDefaultConfig = $ConfigPath -and $ConfigPath.TrimEnd('\', '/').Equals(
    $DefaultConfig.TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)
  $ConfigArg = if ($ConfigPath -and -not $UsesDefaultConfig) { " -Config $(ConvertTo-PwshLiteral $ConfigPath)" } else { '' }

  $Command = "& { `$env:PP2_HOME = $(ConvertTo-PwshLiteral $StateRoot); Import-Module -Name $(ConvertTo-PwshLiteral $ModuleName) -Force; pp2 start $StartTarget$ConfigArg }"
  return New-ScheduledTaskAction -Execute (Get-PwshPath) `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"$Command`""
}

function Test-ModuleRootResolvable {
  <#
  .SYNOPSIS
    Whether importing the module by name would load this copy.

  .DESCRIPTION
    The startup task imports pp2 by name. When the current session loaded the
    module straight from a source tree, that name resolves to whatever
    installed copy exists -- or to nothing -- so the task would silently run
    something else.

    PowerShell only looks at <entry>/<name>/<version>/<name>.psd1, so walking
    up to find a PSModulePath entry would accept a source tree nested anywhere
    beneath one. Ask PowerShell what that name resolves to, and compare it with
    the copy that is actually loaded.
  #>
  param(
    [Parameter(Mandatory)][string]$ModuleRoot,
    [Parameter(Mandatory)][string]$ModuleName,
    [object[]]$Available
  )

  $Resolved = [IO.Path]::GetFullPath($ModuleRoot).TrimEnd('\', '/')
  if ($null -eq $Available) {
    $Available = @(Get-Module -ListAvailable -Name $ModuleName -ErrorAction SilentlyContinue)
  }

  foreach ($Candidate in $Available) {
    $Base = [IO.Path]::GetFullPath($Candidate.ModuleBase).TrimEnd('\', '/')
    if ($Base.Equals($Resolved, [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  return $false
}

function Assert-ModuleOnPSModulePath {
  <#
  .SYNOPSIS
    Refuse to register a task that would import a different pp2 copy.
  #>
  param(
    [Parameter(Mandatory)][string]$ModuleRoot,
    [Parameter(Mandatory)][string]$ModuleName
  )

  if (Test-ModuleRootResolvable -ModuleRoot $ModuleRoot -ModuleName $ModuleName) { return }

  throw "pp2 is loaded from '$ModuleRoot', which is not the copy Import-Module resolves on its own. Install pp2 (Install-PSResource pp2) and register startup from that copy, so the task loads the same module."
}

function Install-StartupTask([string]$ModuleManifestPath, [string]$StateRoot, [string]$ConfigPath, [string[]]$Name = @('all')) {
  $ModuleName = [IO.Path]::GetFileNameWithoutExtension($ModuleManifestPath)
  Assert-ModuleOnPSModulePath -ModuleRoot (Split-Path -Parent $ModuleManifestPath) -ModuleName $ModuleName

  $TaskName = Get-StartupTaskName $Name
  $ActionDef = New-StartupTaskAction -ModuleName $ModuleName -StateRoot $StateRoot -Name $Name -ConfigPath $ConfigPath
  $Account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $Trigger = New-ScheduledTaskTrigger -AtLogOn -User $Account
  # Limited, not Highest: registering a Highest task needs an elevated shell
  # and most services do not need one. A service whose definition sets
  # 'elevated' is raised by pp2 itself when it launches.
  $Principal = New-ScheduledTaskPrincipal -UserId $Account -LogonType Interactive -RunLevel Limited
  # A logon starter has no natural end time, and a missed trigger (the machine
  # was asleep, or the scheduler was busy) should still run. The defaults are
  # a 72-hour limit and no catch-up.
  $Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit ([TimeSpan]::Zero)

  try {
    Register-ScheduledTask -TaskName $TaskName -TaskPath '\' -Action $ActionDef -Trigger $Trigger `
      -Principal $Principal -Settings $Settings -Force -ErrorAction Stop | Out-Null
  }
  catch {
    throw "Failed to register startup task '$TaskName': $($_.Exception.Message)"
  }

  # Register-ScheduledTask can report success without the task existing (a
  # non-elevated Highest task used to); verify instead of trusting the call.
  if (-not (Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue)) {
    throw "Startup task '$TaskName' was not created."
  }

  Write-Host "installed startup task: $TaskName"
}

function Uninstall-StartupTask([string[]]$Name = @('all')) {
  $Requested = @(Get-StartupServiceNames $Name)

  if ($Requested.Count -gt 0) {
    $TaskName = Get-StartupTaskName $Requested
    if (-not (Get-ScheduledTask -TaskName $TaskName -TaskPath '\' -ErrorAction SilentlyContinue)) {
      Write-Host "startup task not installed: $TaskName"
      return
    }
    Unregister-ScheduledTask -TaskName $TaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
    Write-Host "uninstalled startup task: $TaskName"
    return
  }

  $Prefix = Get-StartupTaskBaseName
  $Tasks = @(Get-ScheduledTask -TaskName "$Prefix*" -TaskPath '\' -ErrorAction SilentlyContinue |
    Where-Object { $_.TaskName -eq $Prefix -or $_.TaskName -like "$Prefix (*)" })

  if ($Tasks.Count -eq 0) {
    Write-Host 'no startup tasks installed'
    return
  }

  foreach ($Task in $Tasks) {
    Unregister-ScheduledTask -TaskName $Task.TaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
    Write-Host "uninstalled startup task: $($Task.TaskName)"
  }
}
