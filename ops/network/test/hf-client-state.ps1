# Get-HfClientState and Test-HfCodexEntry against hf-client-cases.json, the same list bootstrap-hf.py
# runs through the bash validator: one list for both, so the two cannot drift apart unnoticed.
# Windows PowerShell 5.1: powershell.exe -NoProfile -File ops\network\test\hf-client-state.ps1
# PowerShell 7:           pwsh -NoProfile -File ops/network/test/hf-client-state.ps1
# Exits non-zero on any failure.
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot '..\scripts\bootstrap-ai-clis.ps1'
$parseErrors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$null, [ref]$parseErrors)
# Only parts of the script are run here, so a syntax error elsewhere in it would go unnoticed.
if ($parseErrors.Count) { throw "bootstrap-ai-clis.ps1 does not parse: $($parseErrors[0].Message) (line $($parseErrors[0].Extent.StartLineNumber))" }
# Load only the definitions this test needs, without running the bootstrap.
foreach ($a in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -match '^\$json' -and $n.Parent.Parent -eq $ast }, $false)) {
  . ([scriptblock]::Create($a.Extent.Text))
}
# The Hugging Face URL and the blocked tools are the script's own lines, not a copy kept here.
foreach ($name in '$hfUrl', '$hfDeny') {
  $found = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq $name }, $true))
  if ($found.Count -ne 1) { throw "hf-client-state.ps1: expected one assignment of $name in bootstrap-ai-clis.ps1, found $($found.Count)" }
  . ([scriptblock]::Create($found[0].Extent.Text))
}
$helpers = 'Read-Utf8', 'Test-Same', 'Test-HfUrl', 'Test-StrictJson', 'Test-UniqueKeys', 'Get-JsonText', 'Get-JsonMembers', 'Read-HfClientState', 'Get-HfClientState', 'Test-HfCodexEntry'
foreach ($f in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
  if ($helpers -contains $f.Name) {
    . ([scriptblock]::Create($f.Extent.Text))
  }
}
# The validators turn any error into "manual review", so a helper missing here would show up only
# as wrong results. Fail loudly instead.
$missing = @($helpers | Where-Object { -not (Get-Command $_ -CommandType Function -ErrorAction SilentlyContinue) })
if ($missing.Count) { throw "hf-client-state.ps1: not defined in bootstrap-ai-clis.ps1: $($missing -join ', ')" }
# The cases are ASCII only (other characters are \u escapes, other bytes base64): Windows PowerShell 5.1
# would read any other byte in the ANSI code page and the zero-width cases would test nothing.
$caseBytes = [IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'hf-client-cases.json'))
foreach ($b in $caseBytes) { if ($b -gt 126) { throw 'hf-client-cases.json must be ASCII only' } }
$cases = [Text.Encoding]::ASCII.GetString($caseBytes) | ConvertFrom-Json
# Both numbers are raised together with the list (bootstrap-hf.py holds the same two), so that a list
# cut short, or a kind of case this file would not know how to set up, fails instead of passing quietly.
$expectedCases = 360
$fsKinds = 'dangling', 'dir', 'link_loop', 'name_too_long', 'relative_folder', 'under_a_file', 'under_a_missing_dir'
if ($cases.Count -ne $expectedCases) { throw "hf-client-cases.json: $($cases.Count) cases were read, $expectedCases expected" }
$seenKinds = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
foreach ($c in $cases) { if ($null -ne $c.PSObject.Properties['fs']) { [void]$seenKinds.Add($c.fs) } }
if (-not $seenKinds.SetEquals([string[]]$fsKinds)) { throw "hf-client-cases.json: its fs kinds are $($seenKinds -join ', ')" }
$u = '"' + $hfUrl + '"'
$deny = '["' + ($hfDeny -join '","') + '"]'
$utf8 = New-Object Text.UTF8Encoding($false)
$tmp = [IO.Path]::Combine([IO.Path]::GetTempPath(), [Guid]::NewGuid().ToString())
[void][IO.Directory]::CreateDirectory([IO.Path]::Combine($tmp, '.gemini'))
$paths = @{ gemini = [IO.Path]::Combine($tmp, '.gemini', 'settings.json'); claude = [IO.Path]::Combine($tmp, '.claude.json') }
$saved = @{ gemini = $env:GEMINI_CLI_HOME; claude = $env:CLAUDE_CONFIG_DIR; profile = $env:USERPROFILE; folder = [Environment]::CurrentDirectory }
# Both current folders (PowerShell's own, and the process's, which .NET reads from) are put inside the
# temporary folder, so that anything a call leaves behind in either shows in the listings below.
$cwd = [IO.Path]::Combine($tmp, 'cwd')
[void][IO.Directory]::CreateDirectory($cwd)
Push-Location -LiteralPath $cwd
[Environment]::CurrentDirectory = $cwd
$goodGemini = '{"url":' + $u + ',"type":"http","excludeTools":' + $deny + '}'
$goodClaude = '{"type":"http","url":' + $u + '}'
$goodFiles = @{ gemini = $utf8.GetBytes('{"mcpServers":{"huggingface":' + $goodGemini + '}}'); claude = $utf8.GetBytes('{"mcpServers":{"huggingface":' + $goodClaude + '}}') }
$script:fail = 0
$script:count = 0
$script:skipped = 0
function Add-Fail([string]$What) { $script:fail++; Write-Host "FAIL $What" }
function Skip-Case([string]$Name, [string]$Client, [string]$Why) { $script:skipped++; Write-Host "SKIP $Name ($Client): $Why" }
# Every name under a folder, to see that a call created and removed nothing.
function Get-Tree([string]$Root) {
  $names = @([IO.Directory]::GetFileSystemEntries($Root, '*', [IO.SearchOption]::AllDirectories))
  [Array]::Sort($names, [StringComparer]::Ordinal)
  return ($names -join "`n")
}
# The ways a caller may have set PowerShell up: the bootstrap's own 'Stop', the default 'Continue',
# and a Set-StrictMode inherited from a profile. The answer must not depend on which.
$ways = [ordered]@{
  'Stop'        = { param($function, $argument) $ErrorActionPreference = 'Stop'; & $function $argument }
  'Continue'    = { param($function, $argument) $ErrorActionPreference = 'Continue'; & $function $argument }
  'strict mode' = { param($function, $argument) Set-StrictMode -Version Latest; & $function $argument }
}
# Calls the function each way with every output stream collected: one value of type $Type must come
# back, the same each time, and nothing may be printed. Returns that value, or a text saying what came
# instead.
function Get-Answer([string]$Function, [string]$Argument, [type]$Type) {
  $seen = @()
  foreach ($way in $ways.Keys) {
    try { $out = @(& $ways[$way] $Function $Argument *>&1) } catch { return "under $way it threw: $($_.Exception.Message)" }
    if ($out.Count -ne 1 -or $out[0] -isnot $Type) { return "under $way, not a single $($Type.Name): " + (@($out | ForEach-Object { [string]$_ }) -join ' | ') }
    $seen += $out[0]
  }
  if (@($seen | Where-Object { $_ -ne $seen[0] }).Count) { return 'it depends on the caller: ' + ($seen -join ', ') + ' under ' + ($ways.Keys -join ', ') }
  return $seen[0]
}
function Get-State([string]$Client) { return Get-Answer 'Get-HfClientState' $Client ([int]) }
# Puts the case in place (a file with these bytes, nothing, or one of the fs kinds of
# hf-client-cases.json), asks for the state, and checks it, that a file is byte for byte what was
# written, and that nothing was created or removed.
function Test-Case([string]$Name, [string]$Client, [int]$Expect, $Bytes, [string]$Fs) {
  $script:count++
  $path = $paths[$Client]
  $root = $tmp
  try {
    if ($Fs) {
      # The settings name is not a file to read (a folder, a link to nothing, a name under a file or
      # under a folder that does not exist), the folder cannot be examined (a link to itself, a name
      # longer than any file system takes), or it is not a full path.
      $root = [IO.Path]::Combine($tmp, 'fs')
      [void][IO.Directory]::CreateDirectory($root)
      $folder = $root
      $path = if ($Client -eq 'gemini') { [IO.Path]::Combine($root, '.gemini', 'settings.json') } else { [IO.Path]::Combine($root, '.claude.json') }
      if ($Fs -ceq 'relative_folder') {
        # Good settings in .\rel, with both current folders (PowerShell's own, and the process's, which
        # .NET reads from) on its parent: a check that did look there would answer 0.
        $folder = 'rel'
        $path = if ($Client -eq 'gemini') { [IO.Path]::Combine($root, 'rel', '.gemini', 'settings.json') } else { [IO.Path]::Combine($root, 'rel', '.claude.json') }
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllBytes($path, $goodFiles[$Client])
        Push-Location -LiteralPath $root
        [Environment]::CurrentDirectory = $root
      }
      elseif ($Fs -ceq 'under_a_file') { $folder = [IO.Path]::Combine($root, 'taken'); [IO.File]::WriteAllBytes($folder, $utf8.GetBytes('x')) }
      elseif ($Fs -ceq 'under_a_missing_dir') { $folder = [IO.Path]::Combine($root, 'missing') }
      elseif ($Fs -ceq 'name_too_long') { $folder = [IO.Path]::Combine($root, ('n' * 300)) }
      elseif ($Fs -ceq 'link_loop') {
        # Left to Linux and macOS: what a Windows link to itself is (a file link, a folder link, or
        # refused) depends on how it was made.
        if ([IO.Path]::DirectorySeparatorChar -eq [char]92) { Skip-Case $Name $Client 'a link to itself is tried off Windows only'; return }
        $folder = [IO.Path]::Combine($root, 'loop')
        New-Item -ItemType SymbolicLink -Path $folder -Target $folder -ErrorAction Stop | Out-Null
      }
      elseif ($Fs -ceq 'dir') { [void][IO.Directory]::CreateDirectory($path) }
      elseif ($Fs -ceq 'dangling') {
        # Windows PowerShell 5.1 links only to something that exists, so the target is removed after.
        # Windows may refuse this user any link at all: the case is then skipped, and counted as such.
        # Anywhere else a link that cannot be made is a fault of the test.
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $target = [IO.Path]::Combine($root, 'nowhere')
        [IO.File]::WriteAllBytes($target, $utf8.GetBytes('x'))
        try { New-Item -ItemType SymbolicLink -Path $path -Target $target -ErrorAction Stop | Out-Null }
        catch { if ([IO.Path]::DirectorySeparatorChar -ne [char]92) { throw }; Skip-Case $Name $Client 'no symbolic link can be made here'; return }
        [IO.File]::Delete($target)
      } else { throw "hf-client-cases.json: unknown fs kind '$Fs' in $Name" }
      $env:GEMINI_CLI_HOME = $folder
      $env:CLAUDE_CONFIG_DIR = $folder
    } elseif ($null -ne $Bytes) { [IO.File]::WriteAllBytes($path, $Bytes) }
    # A name longer than any file system takes cannot be looked up, and the system's own answer stands:
    # an error (manual review) on Linux, macOS and Windows PowerShell 5.1, "nothing there" (no file) on
    # PowerShell 7 on Windows. No folder can have such a name, so nothing is misjudged either way.
    if ($Fs -ceq 'name_too_long' -and [IO.Path]::DirectorySeparatorChar -eq [char]92 -and $PSVersionTable.PSEdition -eq 'Core') { $Expect = 3 }
    $before = Get-Tree $tmp
    $got = Get-State $Client
    $why = ''
    if ($got -isnot [int]) { $why = $got }
    elseif ($got -ne $Expect) { $why = "got $got" }
    elseif (-not $Fs -and $null -ne $Bytes -and -not (Test-Same ([Convert]::ToBase64String([IO.File]::ReadAllBytes($path))) ([Convert]::ToBase64String($Bytes)))) { $why = 'the file was changed' }
    elseif (-not (Test-Same (Get-Tree $tmp) $before)) { $why = 'something was created or removed' }
    if ($why) { Add-Fail "$Name ($Client, expected $Expect): $why" }
  } finally {
    $env:GEMINI_CLI_HOME = $tmp
    $env:CLAUDE_CONFIG_DIR = $tmp
    if ($Fs -ceq 'relative_folder') { Pop-Location; [Environment]::CurrentDirectory = $cwd }
    if ($Fs) { if ([IO.Directory]::Exists($root)) { [IO.Directory]::Delete($root, $true) } }
    else { [IO.File]::Delete($path) }
  }
}
# One check outside the list: $Got must be exactly $Want (an integer state or a boolean).
function Test-Is([string]$Name, $Got, $Want) {
  $script:count++
  if ($null -eq $Got -or $Got.GetType() -ne $Want.GetType() -or $Got -ne $Want) { Add-Fail "${Name}: expected $Want, got $Got" }
}
try {
  $env:GEMINI_CLI_HOME = $tmp
  $env:CLAUDE_CONFIG_DIR = $tmp
  foreach ($c in $cases) {
    $bytes = $null
    $fs = ''
    if ($null -ne $c.PSObject.Properties['fs']) { $fs = $c.fs }
    elseif ($null -ne $c.PSObject.Properties['b64']) { $bytes = [Convert]::FromBase64String($c.b64) }
    elseif ($null -ne $c.PSObject.Properties['text']) { $bytes = $utf8.GetBytes($c.text.Replace('@URL@', $u).Replace('@DENY@', $deny)) }
    if ($c.client -eq 'codex') {
      # check_hf_json's exit status in bash: 0 compatible, 1 not.
      $script:count++
      $got = Get-Answer 'Test-HfCodexEntry' ($utf8.GetString($bytes)) ([bool])
      if ($got -isnot [bool] -or [int](-not $got) -ne $c.expect) { Add-Fail "$($c.name) (codex, expected $($c.expect)): got $got" }
    } else {
      Test-Case $c.name $c.client $c.expect $bytes $fs
    }
  }
  # Windows PowerShell 5.1's ConvertFrom-Json stops at 2 MB; the validator has no such limit.
  $pad = '{"pad":"' + ('x' * 2200000) + '","mcpServers":{"huggingface":'
  Test-Case 'larger than 2 MB' 'gemini' 0 ($utf8.GetBytes($pad + $goodGemini + '}}'))
  Test-Case 'larger than 2 MB' 'claude' 0 ($utf8.GetBytes($pad + $goodClaude + '}}'))
  # A string that never closes, 100 KB of escaped quotes: read once and refused. Scanned again from
  # each quote, as an unanchored regex does, this size takes the better part of a minute.
  $clock = [Diagnostics.Stopwatch]::StartNew()
  Test-Case 'a string that never closes' 'gemini' 1 ($utf8.GetBytes('{"a":"' + ('\"' * 50000)))
  Test-Is 'a string that never closes is refused within 10 seconds' ($clock.Elapsed.TotalSeconds -lt 10) $true
  # A file another program holds open cannot be read: manual review, not "no file". On Windows only:
  # elsewhere nothing stops a second reader (what .NET does about it there is advisory at most).
  if ([IO.Path]::DirectorySeparatorChar -eq [char]92) {
    foreach ($client in 'gemini', 'claude') {
      [IO.File]::WriteAllBytes($paths[$client], $goodFiles[$client])
      $held = [IO.File]::Open($paths[$client], [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
      try { $got = Get-State $client } finally { $held.Dispose(); [IO.File]::Delete($paths[$client]) }
      Test-Is "$client settings held open by another program" $got 1
    }
  }
  # The folder the settings are looked for in. Both files are good ones from here on, so every
  # answer below other than 0 comes from the folder alone.
  foreach ($client in 'gemini', 'claude') { [IO.File]::WriteAllBytes($paths[$client], $goodFiles[$client]) }
  try {
    # Each client's folder is worked out on its own: with no folder at all for Gemini, Claude's
    # settings are still read.
    $env:CLAUDE_CONFIG_DIR = $tmp
    $env:GEMINI_CLI_HOME = $null
    $env:USERPROFILE = $null
    Test-Is 'gemini with no folder to look in' (Get-State 'gemini') 1
    Test-Is 'claude while gemini has no folder' (Get-State 'claude') 0
    $env:USERPROFILE = $saved.profile
    # A drive that does not exist (Windows): manual review for that client, silently, and the other
    # client is not affected. Join-Path would report an error here.
    $free = @('ZYXWVUTSRQPONMLKJIHGFED'.ToCharArray() | Where-Object { -not [IO.Directory]::Exists("${_}:\") })
    if ([IO.Path]::DirectorySeparatorChar -eq [char]92 -and $free.Count) {
      $env:GEMINI_CLI_HOME = "$($free[0]):\no-such-profile"
      Test-Is 'gemini folder on a drive that does not exist' (Get-State 'gemini') 1
      Test-Is 'claude while the gemini folder is on a drive that does not exist' (Get-State 'claude') 0
      $env:GEMINI_CLI_HOME = $tmp
      $env:CLAUDE_CONFIG_DIR = "$($free[0]):\no-such-profile"
      Test-Is 'claude folder on a drive that does not exist' (Get-State 'claude') 1
      Test-Is 'gemini while the claude folder is on a drive that does not exist' (Get-State 'gemini') 0
    }
    # Windows shapes that are not full paths although their roots exist: a drive with no separator
    # after it, the drive alone, and a folder under the root of the current drive.
    if ([IO.Path]::DirectorySeparatorChar -eq [char]92) {
      $env:CLAUDE_CONFIG_DIR = $tmp
      foreach ($odd in ($tmp.Substring(0, 2) + 'rel'), $tmp.Substring(0, 2), '\rel') {
        $env:GEMINI_CLI_HOME = $odd
        Test-Is "gemini folder given as $odd" (Get-State 'gemini') 1
      }
      Test-Is 'claude while the gemini folder is not a full path' (Get-State 'claude') 0
      # A full path whose name Windows refuses to look up (it holds a wildcard): an error that is not
      # "not found", so manual review. The two good files are still in place: an answer of 0 would mean
      # another folder was read.
      $env:GEMINI_CLI_HOME = $tmp + '\a?b'
      Test-Is 'gemini folder with a name Windows refuses' (Get-State 'gemini') 1
      $env:GEMINI_CLI_HOME = $tmp
      $env:CLAUDE_CONFIG_DIR = $tmp + '\a?b'
      Test-Is 'claude folder with a name Windows refuses' (Get-State 'claude') 1
    }
  } finally {
    $env:USERPROFILE = $saved.profile
    $env:GEMINI_CLI_HOME = $tmp
    $env:CLAUDE_CONFIG_DIR = $tmp
    foreach ($client in 'gemini', 'claude') { [IO.File]::Delete($paths[$client]) }
  }
  # Get-HfClientState hands on one integer or 1: stray output from the reader must never reach the
  # callers' -eq, where @($false, $false, 1) -eq 0 would be taken for "compatible".
  $reader = ${function:Read-HfClientState}
  try {
    foreach ($stray in { $false; $false; 1 }, { $true; 0 }, { 0; 0 }, { '0' }, { $null }, { }, { 0.0 }, { throw 'x' }) {
      Set-Item -Path function:Read-HfClientState -Value $stray
      $script:count++
      $got = try { Get-HfClientState 'gemini' } catch { 'threw' }
      if ($got -isnot [int] -or $got -ne 1) { Add-Fail "stray output {$stray}: got $got" }
    }
  } finally { Set-Item -Path function:Read-HfClientState -Value $reader }
  # The Gemini caller, cut out of the script and run with stand-ins. Add-GeminiHf joins the folder
  # names with Join-Path before its own try, and that cmdlet reports an error for some folders: the
  # run must record the failure and go on, not end there.
  $caller = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -match 'SkipGemini' -and $n.Extent.Text -match "Get-HfClientState 'gemini'" }, $true))
  if ($caller.Count -ne 1) { throw "hf-client-state.ps1: the Gemini caller was not found in bootstrap-ai-clis.ps1 ($($caller.Count) matches)" }
  $recorded = New-Object 'Collections.Generic.List[string]'
  function Have($c) { return $true }
  function Log($m) { }
  function Add-Failure([string]$Name, [string]$Why) { $recorded.Add($Name) }
  function Add-GeminiHf { throw 'Cannot find drive.' }
  $SkipGemini = $false
  $outcome = try { . ([scriptblock]::Create($caller[0].Extent.Text)) *>&1 | Out-Null; 'went on' } catch { 'the run ended' }
  Test-Is 'gemini caller when Add-GeminiHf fails outright' ($outcome + '; recorded: ' + ($recorded -join ' ')) 'went on; recorded: hf-mcp-gemini'
} finally {
  $env:GEMINI_CLI_HOME = $saved.gemini
  $env:CLAUDE_CONFIG_DIR = $saved.claude
  $env:USERPROFILE = $saved.profile
  Pop-Location
  [Environment]::CurrentDirectory = $saved.folder
  Remove-Item -Recurse -Force -LiteralPath $tmp
}
$note = if ($script:skipped) { ", $script:skipped skipped" } else { '' }
Write-Host "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)): $script:count cases, $script:fail failures$note"
exit [int]($script:fail -ne 0)
