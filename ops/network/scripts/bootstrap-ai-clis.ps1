<#
Install Claude Code, OpenAI Codex CLI, Gemini CLI, Antigravity CLI (agy) and the
Hugging Face CLI (hf) on this Windows machine, and register Hugging Face's MCP
server with Codex and Gemini (Gemini in Windows PowerShell 5.1 only; elsewhere
the entry is printed). Claude Code, Codex, agy and hf are put in place by
their official installers, each run in a child PowerShell so that its own exit
or StrictMode cannot end this script (npm is the fallback for Codex); Gemini CLI
is an npm package, so Node.js LTS is installed for it; hf's installer needs
Python 3.10+, so Python 3.13 is installed when no 3.10+ is present. Idempotent:
rerun to upgrade.

winget (App Installer; present on Windows 10 1809+ and 11) is needed only to
install Node.js, Python or Git. Node's MSI needs elevation: run from an elevated
PowerShell, or over SSH as a member of Administrators (those SSH sessions are
already elevated).

Usage: powershell -ExecutionPolicy Bypass -File scripts\bootstrap-ai-clis.ps1 [-SkipClaude] [-SkipCodex] [-SkipGemini] [-SkipAgy] [-SkipNode] [-WithNode] [-SkipHf] [-WithClaudeHfMcp] [-WithGit]
  -SkipClaude, -SkipCodex, -SkipGemini, -SkipAgy   leave that CLI alone
  -SkipHf           no hf CLI and no Hugging Face MCP registration
  -WithClaudeHfMcp  also register the Hugging Face MCP server with Claude Code (see register_hf_mcp in bootstrap-ai-clis.sh)
  -SkipNode    never install Node.js (Gemini then needs Node 20+ already)
  -WithNode    install Node.js 20+ even when Gemini is skipped (the trimurti-ops MCP server needs it)
  -WithGit     also install Git for Windows (the Bash tool for Claude Code)
  -h, --help   this text
  The bootstrap-ai-clis.sh spellings work too: --skip-claude --skip-codex --skip-gemini --skip-agy --skip-node --with-node --skip-hf --with-claude-hf-mcp --with-git
Exit: 0 every requested CLI is installed, 1 something failed (the last line says what), 2 bad arguments.
#>
$ErrorActionPreference = 'Stop'

function Show-Usage([int]$Code, [string]$Why) {
  $text = (((Get-Content -LiteralPath $PSCommandPath -Raw) -split '#>')[0] -replace '^\s*<#\r?\n', '').TrimEnd()
  if ($Code -eq 0) { Write-Host $text } else { [Console]::Error.WriteLine("$Why`n$text") }
  exit $Code
}
$SkipClaude = $false; $SkipCodex = $false; $SkipGemini = $false; $SkipAgy = $false; $SkipNode = $false; $WithNode = $false; $WithGit = $false
$SkipHf = $false; $WithClaudeHfMcp = $false
foreach ($a in $args) {
  switch -regex ("$a") {
    '^(-h|-help|--help|-\?|/\?)$'   { Show-Usage 0 }
    '^(-SkipClaude|--skip-claude)$' { $SkipClaude = $true }
    '^(-SkipCodex|--skip-codex)$'   { $SkipCodex = $true }
    '^(-SkipGemini|--skip-gemini)$' { $SkipGemini = $true }
    '^(-SkipAgy|--skip-agy)$'       { $SkipAgy = $true }
    '^(-SkipNode|--skip-node)$'     { $SkipNode = $true }
    '^(-WithNode|--with-node)$'     { $WithNode = $true }
    '^(-SkipHf|--skip-hf)$'         { $SkipHf = $true }
    '^(-WithClaudeHfMcp|--with-claude-hf-mcp)$' { $WithClaudeHfMcp = $true }
    '^(-WithGit|--with-git)$'       { $WithGit = $true }
    default                         { Show-Usage 2 "unknown argument: $a" }
  }
}

# TLS 1.2 for PSGallery and the installers where .NET does not leave the choice to Windows
if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 }
$PsExe = (Get-Process -Id $PID).Path
$Failed = New-Object System.Collections.Generic.List[string]
# hf prints a once-a-day update/skill hint on stderr, which a version probe would read (and which
# Windows PowerShell turns into an error when stderr is redirected). Only the hints; `hf update` still checks.
$env:HF_HUB_DISABLE_UPDATE_CHECK = '1'

function Log($m)  { Write-Host "==> $m" -ForegroundColor Cyan }
function Have($c) { return [bool](Get-Command $c -ErrorAction SilentlyContinue) }
function Add-Failure([string]$Name, [string]$Why) { Write-Warning $Why; $Failed.Add($Name) }
function Refresh-Path {
  $m = [Environment]::GetEnvironmentVariable('Path', 'Machine'); $u = [Environment]::GetEnvironmentVariable('Path', 'User')
  if ($m) { $env:Path = "$m;$u" }
}
# Run a native command with its stderr shown as plain text: Windows PowerShell 5.1 turns redirected
# stderr lines into error records, which 'Stop' makes fatal (npm's notices, winget's progress).
# Returns the exit code.
function Invoke-Native([string]$Exe, [string[]]$ArgList = @()) {
  $ErrorActionPreference = 'Continue'
  try { & $Exe @ArgList 2>&1 | ForEach-Object { "$_" } | Out-Host } catch { Write-Warning "${Exe}: $($_.Exception.Message)"; return 127 }
  return $LASTEXITCODE
}
# The first line of '<cli> --version' that looks like a version, from stdout only (a warning on stderr is not a version).
function Get-CliVersion($c) {
  $ErrorActionPreference = 'Continue'
  $v = $null
  try { $v = & $c --version 2>$null | ForEach-Object { "$_" } | Where-Object { $_ -match '\d+\.\d+' } | Select-Object -First 1 } catch { }
  if ($v) { return $v.Trim() } else { return '(no version output)' }
}
function Get-NodeMajor {
  if (-not (Have 'node')) { return 0 }
  if ((Get-CliVersion 'node') -match '(\d+)\.\d+') { return [int]$Matches[1] } else { return 0 }
}
# winget is a per-user Store app and can be missing from PATH in an SSH session; find it.
function Find-Winget {
  $c = Get-Command winget.exe -ErrorAction SilentlyContinue
  if ($c) { return $c.Source }
  if ($env:LOCALAPPDATA) { $p = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'; if (Test-Path $p) { return $p } }
  $q = Get-ChildItem 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_*\winget.exe' -ErrorAction SilentlyContinue |
       Sort-Object FullName -Descending | Select-Object -First 1
  if ($q) { return $q.FullName }
  return $null
}
$Winget = Find-Winget
function Winget-Install($id) {
  if (-not $Winget) {
    Write-Warning "winget not found, so $id cannot be installed. Install 'App Installer' from the Microsoft Store (or run: Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.DesktopAppInstaller_8wekyb3d8bbwe), log in to the desktop once, then rerun."
    return $false
  }
  $rc = Invoke-Native $Winget @('install', '--id', $id, '-e', '--silent', '--disable-interactivity', '--accept-source-agreements', '--accept-package-agreements')
  if ($rc -eq -1978334967) { Write-Warning "$id is installed; restart this PC to finish (winget 0x8A150109)"; return $true }
  # benign: 0x8A15002B no applicable update, 0x8A150061 package already installed, 0x8A15010D another version
  # is already installed, 0x8A15010E a higher version is already installed, 0x8A15004F upgrade version not newer
  $benign = 0, -1978335189, -1978335135, -1978334963, -1978334962, -1978335153
  if ($benign -notcontains $rc) { Write-Warning "winget install $id failed ($rc)"; return $false }
  return $true
}
function Npm-Global($pkg) { return ((Invoke-Native 'npm' @('install', '-g', '--no-fund', '--no-audit', $pkg)) -eq 0) }
# A vendor's install.ps1 in a child PowerShell: an 'exit' or Set-StrictMode in it stays there. Returns
# its exit code. $Flags go to the script's own param block (hf's -NoModifyPath), which Invoke-Expression cannot pass.
function Invoke-Installer([string]$Url, [string]$Flags = '') {
  # Only the download is made terminating: a vendor installer that relies on the default 'Continue'
  # (Windows PowerShell 5.1 turns redirected native stderr into error records) keeps working.
  $cmd = "if ([int][Net.ServicePointManager]::SecurityProtocol -ne 0) { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 }; try { `$s = Invoke-RestMethod -Uri '$Url' -ErrorAction Stop } catch { exit 1 }; "
  if ($Flags) { $cmd += "& ([scriptblock]::Create(`$s)) $Flags" }
  else { $cmd += "Invoke-Expression `$s" }
  return (Invoke-Native $PsExe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd))
}
# Put a directory on the user's persistent PATH (and this session's) once.
function Add-UserPath($dir) {
  $u = "$([Environment]::GetEnvironmentVariable('Path', 'User'))"
  if (($u -split ';') -notcontains $dir) { [Environment]::SetEnvironmentVariable('Path', ($u.TrimEnd(';') + ';' + $dir).TrimStart(';'), 'User') }
  if (($env:Path -split ';') -notcontains $dir) { $env:Path += ";$dir" }
}
# A native command's output (stdout and stderr as text) and exit code, for a check.
function Invoke-Captured([string]$Exe, [string[]]$ArgList = @()) {
  $ErrorActionPreference = 'Continue'
  $global:LASTEXITCODE = 1   # stays 1 if the command never starts
  try { $out = (& $Exe @ArgList 2>&1 | ForEach-Object { "$_" }) -join "`n" } catch { $out = $_.Exception.Message }
  return @{ Out = "$out".Trim(); Code = $LASTEXITCODE }
}
# The hf installer builds a venv, so it needs Python 3.10+ and installs none. The WindowsApps
# python.exe stub prints no version, so it counts as missing.
function Test-Python {
  foreach ($probe in @(@('py', '-3', '--version'), @('python', '--version'))) {
    if (-not (Have $probe[0])) { continue }
    $r = Invoke-Captured $probe[0] $probe[1..($probe.Count - 1)]
    if ($r.Code -eq 0 -and $r.Out -match 'Python 3\.(\d+)\.' -and [int]$Matches[1] -ge 10) { return $true }
  }
  return $false
}
# A child process reads a candidate user config in isolation, without this checkout's MCP entry.
# The parent's CODEX_HOME and working directory are never modified. No OAuth/server calls.
function Invoke-CodexConfig([string]$Dir, [string]$Action) {
  $quoted = $Dir.Replace("'", "''")
  $cmd = "`$ErrorActionPreference = 'Stop'; `$env:CODEX_HOME = '$quoted'; Set-Location -LiteralPath '$quoted'; try { `$ErrorActionPreference = 'Continue'; `$global:LASTEXITCODE = 1; & codex mcp $Action --json 2>`$null; exit `$LASTEXITCODE } catch { exit 1 }"
  return (Invoke-Captured $PsExe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $cmd))
}
function Test-HfCodexEntry([string]$Json) {
  try {
    # This JSON is codex's own output, one small object, so ConvertFrom-Json reads it. The values in it
    # come from the user's config.toml and are compared exactly (Test-Same), not with -cnotcontains.
    # ConvertFrom-Json refuses the whole text for two header names that differ only in case, or an empty
    # one: such an entry is reported as incompatible here, which writes nothing.
    # The entry must be an object: handed an array, member lookup would reach into its elements.
    if (-not [regex]::IsMatch($Json, '\A[ \t\r\n]*\{')) { return $false }
    $entry = $Json | ConvertFrom-Json -ErrorAction Stop
    # Only "enabled": false switches the server off, as in bash. The member is looked up through
    # PSObject: under an inherited Set-StrictMode, $entry.enabled throws when codex prints none.
    $enabled = $entry.PSObject.Properties['enabled']
    $url = $entry.transport.url
    if (($null -ne $enabled -and $enabled.Value -is [bool] -and -not $enabled.Value) -or $url -isnot [string] -or -not (Test-HfUrl $url)) { return $false }
    $have = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($t in @($entry.disabled_tools)) { if ($t -is [string]) { [void]$have.Add($t) } }
    foreach ($tool in $hfDeny) { if (-not $have.Contains($tool)) { return $false } }
    return $true
  } catch { return $false }
}
function Register-CodexHf {
  $userDir = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
  $cfg = Join-Path $userDir 'config.toml'
  $stage = Join-Path ([IO.Path]::GetTempPath()) ('trimurti-hf-mcp-' + [guid]::NewGuid().ToString('N'))
  try {
    New-Item -ItemType Directory -Path $stage | Out-Null
    $candidate = Join-Path $stage 'config.toml'
    $exists = Test-Path -LiteralPath $cfg
    $original = $null
    if ($exists) { $original = [IO.File]::ReadAllBytes($cfg); [IO.File]::WriteAllBytes($candidate, $original) }
    if ((Invoke-CodexConfig $stage 'list').Code -ne 0) { throw 'user config could not be parsed; left unchanged' }
    $entry = Invoke-CodexConfig $stage 'get huggingface'
    if ($entry.Code -eq 0) {
      if (-not (Test-HfCodexEntry $entry.Out)) { throw 'existing user huggingface entry has an incompatible URL, disabled server, or missing blocked tools; left unchanged' }
      Log 'codex: compatible user huggingface MCP server already configured; left as is'; return
    }
    $addition = (@('', '# Hugging Face MCP (ops/network bootstrap). Sign in once: codex mcp login huggingface',
      '[mcp_servers.huggingface]', ('url = "{0}?login"' -f $hfUrl),
      ('disabled_tools = [{0}]' -f (($hfDeny | ForEach-Object { '"' + $_ + '"' }) -join ', '))) -join "`n") + "`n"
    [IO.File]::AppendAllText($candidate, $addition)
    $entry = Invoke-CodexConfig $stage 'get huggingface'
    if ($entry.Code -ne 0 -or -not (Test-HfCodexEntry $entry.Out)) { throw 'cannot safely append to this user config; left unchanged. Add the Hugging Face entry manually.' }
    if ($exists) {
      if (-not (Test-Path -LiteralPath $cfg) -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($cfg)) -cne [Convert]::ToBase64String($original)) { throw 'user config changed during validation; rerun' }
    } elseif (Test-Path -LiteralPath $cfg) { throw 'user config appeared during validation; rerun' }
    New-Item -ItemType Directory -Force -Path $userDir | Out-Null
    [IO.File]::AppendAllText($cfg, $addition) # Preserve existing bytes, permissions and user entries.
    Log 'codex: added the user huggingface MCP server'
  } catch { Add-Failure 'hf-mcp-codex' "codex: $($_.Exception.Message)" }
  finally { if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force } }
}
# Settings files are read as bash reads them (utf-8-sig): a BOM is dropped and invalid UTF-8 throws.
function Read-Utf8([byte[]]$Bytes) {
  $n = if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { 3 } else { 0 }
  return (New-Object Text.UTF8Encoding($false, $true)).GetString($Bytes, $n, $Bytes.Length - $n)
}
# Plain JSON only (RFC 8259), the grammar bash's json.loads applies once NaN and Infinity are refused.
# ConvertFrom-Json cannot be the gatekeeper: Windows PowerShell 5.1's also takes single quotes, bare
# keys and NaN, PowerShell 7's takes comments. Anything else is left for manual review. The check runs
# in .NET regexes, since a PowerShell loop over a large .claude.json takes many seconds.
$jsonString = '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"'
$jsonScalar = '-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null'
$jsonToken = [regex]($jsonString + '|' + $jsonScalar + '|[{}\[\],:]')
# The same tokens and the whitespace between them, each match held (\G) to the end of the one before.
$jsonLex = [regex]('\G(?:[ \t\r\n]+|' + $jsonString + '|' + $jsonScalar + '|[{}\[\],:])')
$jsonMember = [regex]('(' + $jsonString + ')([ \t\r\n]*:)?|[{}]')
$jsonEscape = [regex]'\\(?:u([0-9A-Fa-f]{4})|(["\\/bfnrt]))'
$jsonUnescape = [Text.RegularExpressions.MatchEvaluator]{ param($e) if ($e.Groups[1].Success) { [string][char][Convert]::ToInt32($e.Groups[1].Value, 16) } else { switch -CaseSensitive ($e.Groups[2].Value) { 'b' { "`b" } 'f' { "`f" } 'n' { "`n" } 'r' { "`r" } 't' { "`t" } default { $e.Groups[2].Value } } } }
$jsonString = [regex]$jsonString
$jsonScalar = [regex]$jsonScalar
$jsonWs = [regex]'[ \t\r\n]+'
$jsonFold = [regex]'\{(?:":[0"](?:,":[0"])*)?\}|\[(?:[0"](?:,[0"])*)?\]'
# Nesting deeper than this is left for manual review, here and in the bash validator.
$jsonMaxDepth = 100
# Exact equality, character for character, as bash's == compares. -ceq, -cne and -cnotcontains compare
# by culture and skip zero-width and other invisible characters: "hf_jobs" followed by U+200D would
# equal "hf_jobs". Nothing read from a settings file is compared with them.
function Test-Same([string]$A, [string]$B) { return [string]::Equals($A, $B, [StringComparison]::Ordinal) }
function Test-HfUrl([string]$Url) { return (Test-Same $Url $hfUrl) -or (Test-Same $Url ($hfUrl + '?login')) }
function Test-StrictJson([string]$T) {
  # Read left to right, every character must belong to a token or to the whitespace between tokens.
  # The scan stops at the first character that fits neither; unanchored, it would start again at
  # every quote of a string that never closes, which takes minutes on a large broken file.
  if ($jsonLex.Replace($T, '').Length -ne 0) { return $false }
  # Then the structure: strings become ", other scalars 0, and well-formed innermost arrays and
  # objects fold to 0 until a single value is left. One pass folds one level of nesting, so
  # $jsonMaxDepth passes fold a document nested that deep; a deeper one is left unfolded.
  $s = $jsonWs.Replace($jsonScalar.Replace($jsonString.Replace($T, '"'), '0'), '')
  for ($pass = 0; $pass -lt $jsonMaxDepth -and $s.Length -gt 1; $pass++) {
    $before = $s.Length
    $s = $jsonFold.Replace($s, '0')
    if ($s.Length -eq $before) { break }  # nothing folded: not well formed
  }
  return (Test-Same $s '0') -or (Test-Same $s '"')
}
# A repeated key at any depth needs manual review, as in the bash validator: a reader keeps one of
# them, the client may keep another. Keys compare as decoded text; only escaped ones need decoding.
function Test-UniqueKeys([string]$T) {
  $open = New-Object 'Collections.Generic.Stack[object]'
  foreach ($m in $jsonMember.Matches($T)) {
    $v = $m.Value
    $c = [int]$v[0]
    if ($c -eq 123) { $open.Push([Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)) }  # {
    elseif ($c -eq 125) { [void]$open.Pop() }  # }
    elseif ($m.Groups[2].Success) {
      $k = $m.Groups[1].Value
      $k = $k.Substring(1, $k.Length - 2)
      # Escapes are decoded by hand: Windows PowerShell's ConvertFrom-Json turns "\/Date(n)\/" into a DateTime.
      if ($k.IndexOf([char]92) -ge 0) { $k = $jsonEscape.Replace($k, $jsonUnescape) }
      if (-not $open.Peek().Add($k)) { return $false }
    }
  }
  return $true
}
# The text of a JSON string token: quotes off, escapes decoded.
function Get-JsonText([string]$Token) {
  $s = $Token.Substring(1, $Token.Length - 2)
  if ($s.IndexOf([char]92) -ge 0) { $s = $jsonEscape.Replace($s, $jsonUnescape) }
  return $s
}
# The members of the JSON object whose "{" is token $At: decoded name -> index of the first token of
# its value. The names go into an ordinal dictionary, as bash's dict holds them. PowerShell's own
# member lookup ignores case ("MCPServers" would find mcpServers), and ConvertFrom-Json refuses a
# whole file for an "a" beside an "A" or for an empty name, so neither reads a settings file here.
# Token characters are compared as numbers: 123 {  125 }  91 [  93 ]  34 "  58 :  44 ,
function Get-JsonMembers($Tok, [int]$At) {
  $members = New-Object 'Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
  $depth = 0
  for ($i = $At; $i -lt $Tok.Count; $i++) {
    $c = [int]$Tok[$i].Value[0]
    # Directly inside this object (depth 1), a string followed by a colon is a member name.
    if ($c -eq 123 -or $c -eq 91) { $depth++ }
    elseif ($c -eq 125 -or $c -eq 93) { $depth--; if ($depth -eq 0) { break } }
    elseif ($depth -eq 1 -and $c -eq 34 -and [int]$Tok[$i + 1].Value[0] -eq 58) { $members[(Get-JsonText $Tok[$i].Value)] = $i + 2 }
  }
  return $members
}
# 0 compatible, 3 absent, 1 unsupported/incompatible. The same rules, in the same order, as
# check_client_hf in bootstrap-ai-clis.sh; both run the cases in ops/network/test/hf-client-cases.json.
function Read-HfClientState([string]$Client) {
  try {
    # Only the requested client's path is built, so a broken GEMINI_CLI_HOME cannot spoil Claude's
    # answer. .NET joins the names: Join-Path reports an error for a drive that does not exist.
    if ($Client -eq 'claude') {
      $dir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { $env:USERPROFILE }
      if (-not $dir) { return 1 }
      $cfg = [IO.Path]::Combine($dir, '.claude.json')
    } else {
      $dir = if ($env:GEMINI_CLI_HOME) { $env:GEMINI_CLI_HOME } else { $env:USERPROFILE }
      if (-not $dir) { return 1 }
      $cfg = [IO.Path]::Combine($dir, '.gemini', 'settings.json')
    }
    # The folder must be a full path on a root that exists, or manual review. The client would look for
    # a relative folder from wherever it is started; here PowerShell and .NET would each start from a
    # different one (the process's current folder does not follow Set-Location). The folder is tested as
    # it was given, not the joined path: PowerShell 7 joins "C:" and a name as "C:\name", a full path,
    # where Windows PowerShell 5.1 gives "C:name". And a drive that is not there is not "no file".
    $full = if ([IO.Path]::DirectorySeparatorChar -eq [char]47) { '^/' } else { '^(?:[A-Za-z]:[\\/]|[\\/]{2})' }
    if (-not [regex]::IsMatch($dir, $full) -or -not [IO.Directory]::Exists([IO.Path]::GetPathRoot($cfg))) { return 1 }
    # "No file" (3) only when nothing bears the name. GetAttributes sees the name itself, so a dangling
    # link is found, then cannot be opened: manual review, like any other file that cannot be read.
    try { [void][IO.File]::GetAttributes($cfg) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return 3 }
    $raw = Read-Utf8 ([IO.File]::ReadAllBytes($cfg))
    if (-not (Test-StrictJson $raw) -or -not (Test-UniqueKeys $raw)) { return 1 }
    $tok = $jsonToken.Matches($raw)
    # The root must be an object.
    if ([int]$tok[0].Value[0] -ne 123) { return 1 }
    $at = 0
    $root = Get-JsonMembers $tok 0
    if (-not $root.TryGetValue('mcpServers', [ref]$at)) { return 3 }
    # An mcpServers that is null, an array or a string needs manual review; absent means absent.
    if ([int]$tok[$at].Value[0] -ne 123) { return 1 }
    $servers = Get-JsonMembers $tok $at
    if (-not $servers.TryGetValue('huggingface', [ref]$at)) { return 3 }
    if ([int]$tok[$at].Value[0] -ne 123) { return 1 }
    $entry = Get-JsonMembers $tok $at
    # url, type and httpUrl are strings wherever they appear, for either client.
    $p = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    foreach ($name in 'url', 'type', 'httpUrl') {
      if ($entry.TryGetValue($name, [ref]$at)) {
        $t = $tok[$at].Value
        if ([int]$t[0] -ne 34) { return 1 }
        $p[$name] = Get-JsonText $t
      }
    }
    $typed = $p.ContainsKey('url') -and $p.ContainsKey('type') -and (Test-Same $p['type'] 'http')
    if ($Client -eq 'claude') {
      if ($typed -and (Test-HfUrl $p['url'])) { return 0 }
      return 1
    }
    # Gemini CLI 0.61 writes url + type "http"; older settings carry the deprecated httpUrl. Either
    # counts, and whichever of the two is present must be the Hugging Face URL.
    if (-not ($p.ContainsKey('httpUrl') -or $typed)) { return 1 }
    foreach ($name in 'httpUrl', 'url') { if ($p.ContainsKey($name) -and -not (Test-HfUrl $p[$name])) { return 1 } }
    # excludeTools must be an array of strings that holds every blocked tool. The names are collected
    # and looked up here, in an ordinal set: handed back from a function, a list of one would arrive
    # as a bare string.
    if (-not $entry.TryGetValue('excludeTools', [ref]$at)) { return 1 }
    if ([int]$tok[$at].Value[0] -ne 91) { return 1 }
    $have = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    for ($i = $at + 1; ; $i++) {
      $t = $tok[$i].Value
      $c = [int]$t[0]
      if ($c -eq 93) { break }
      if ($c -eq 44) { continue }
      if ($c -ne 34) { return 1 }  # an item that is not a string
      [void]$have.Add((Get-JsonText $t))
    }
    foreach ($tool in $hfDeny) { if (-not $have.Contains($tool)) { return 1 } }
    return 0
  } catch { return 1 }
}
# Exactly one integer leaves here, whatever the reader wrote to the pipeline: the callers test the
# state with -eq, which on a list is a filter and could take stray output for "compatible".
function Get-HfClientState([string]$Client) {
  try { $state = @(Read-HfClientState $Client) } catch { return 1 }
  if ($state.Count -eq 1 -and $state[0] -is [int]) { return $state[0] }
  return 1
}
# Gemini's settings.json is only ever created, never edited: an existing file (which may hold other
# servers' settings) is left byte-for-byte as it is and the entry is printed for a manual paste.
# Never `gemini mcp add` (or `remove`): Gemini 0.61 writes back the whole mcpServers map as loaded,
# with every ${VAR} already expanded, so another server's secret would be saved in the clear.
# Parity with add_gemini_hf in bootstrap-ai-clis.sh: same bytes, same return codes.
# 0 created; 4 nothing written, snippet printed (settings.json exists, or not Windows PowerShell 5.1); 1 could not create.
function Add-GeminiHf {
  $geminiDir = if ($env:GEMINI_CLI_HOME) { $env:GEMINI_CLI_HOME } else { $env:USERPROFILE }
  $dir = Join-Path $geminiDir '.gemini'
  $cfg = Join-Path $dir 'settings.json'
  # The entry in the layout of Python's json.dumps(indent=2). Single quotes keep ${HF_TOKEN} literal.
  $tools = @($hfDeny | ForEach-Object { '    "' + $_ + '"' })
  for ($k = 0; $k -lt $tools.Count - 1; $k++) { $tools[$k] += ',' }
  $entry = @('{', ('  "url": "' + $hfUrl + '",'), '  "type": "http",', '  "headers": {',
    '    "Authorization": "Bearer ${HF_TOKEN}"', '  },', '  "excludeTools": [') + $tools + @('  ]', '}')
  $doc = (@('{', '  "mcpServers": {', ('    "huggingface": ' + $entry[0])) + @($entry[1..($entry.Count - 1)] | ForEach-Object { '    ' + $_ }) + @('  }', '}')) -join "`n"
  # Creation is verified on Windows PowerShell 5.1 (and Linux in the .sh) only. Anywhere else (PowerShell 7,
  # or an older PowerShell without PSEdition) the entry is printed for a manual setup.
  if ($PSVersionTable.PSEdition -cne 'Desktop') {
    Write-Host ('gemini: automatic setup is verified on Linux and Windows PowerShell 5.1 only; nothing was written. ' +
      'To finish, add this entry inside the top-level "mcpServers" object of ' + $cfg + ' (create "mcpServers": { } ' +
      'if it has none; if the file does not exist, create it, readable only by you, as {"mcpServers": { }} ' +
      'with the entry inside), then rerun:')
    Write-Host ('"huggingface": ' + ($entry -join "`n"))
    return 4
  }
  # GetAttributes sees the name itself, a dangling link included, so nothing is created through one.
  $taken = { try { [void][IO.File]::GetAttributes($cfg); $true } catch { $false } }
  if (-not (& $taken)) {
    $made = $false
    try {
      New-Item -ItemType Directory -Force -Path $dir | Out-Null
      # Only this user can open the new file, from the moment it exists. CreateNew refuses any
      # existing name, so a file created meanwhile is never overwritten.
      $acl = New-Object Security.AccessControl.FileSecurity
      $acl.SetAccessRuleProtection($true, $false)
      $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule([Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow')))
      $w = [Security.AccessControl.FileSystemRights]::Write
      $fs = New-Object IO.FileStream($cfg, [IO.FileMode]::CreateNew, $w, [IO.FileShare]::None, 4096, [IO.FileOptions]::None, $acl)
      $made = $true
      try { $bytes = [Text.Encoding]::UTF8.GetBytes($doc + "`n"); $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
      return 0
    } catch {
      # After CreateNew the file is this run's own, half written: remove it, so neither Gemini nor the
      # next run reads a broken settings.json as the user's own.
      if ($made) {
        try { [IO.File]::Delete($cfg) } catch { Write-Warning "gemini: could not remove the partly written $cfg; delete it, then rerun" }
        return 1
      }
      if (-not (& $taken)) { return 1 }
    }
  }
  Write-Host ("gemini: $cfg already exists and was left unchanged. To finish, add this entry inside its top-level " +
    '"mcpServers" object (create "mcpServers": { } if it has none), then rerun:')
  Write-Host ('"huggingface": ' + ($entry -join "`n"))
  return 4
}
# Node 20+ at most once per run; $true when it is on PATH afterwards.
$NodeOk = $null
function Install-Node {
  if ($null -ne $script:NodeOk) { return $script:NodeOk }
  $script:NodeOk = $false
  if ((Get-NodeMajor) -ge 20) { Log "node $(Get-CliVersion 'node') present"; $script:NodeOk = $true; return $true }
  Log 'installing Node.js LTS (Gemini CLI and the trimurti-ops MCP server need 20+)'
  if (-not (Winget-Install 'OpenJS.NodeJS.LTS')) { Add-Failure 'node' 'Node.js install FAILED'; return $false }
  Refresh-Path
  if ((Get-NodeMajor) -lt 20) {
    if (Have 'node') { Add-Failure 'node' "node on PATH is still older than 20 ($(Get-CliVersion 'node') at $((Get-Command node).Source)); remove that one or put $env:ProgramFiles\nodejs first on PATH, then rerun" }
    else { Add-Failure 'node' 'node is still not on PATH; open a new terminal and rerun' }
    return $false
  }
  Log "node $(Get-CliVersion 'node') installed"
  $script:NodeOk = $true; return $true
}

if (-not $SkipNode -and (-not $SkipGemini -or $WithNode)) { [void](Install-Node) }

if ($WithGit -and -not (Have 'git')) {
  Log 'installing Git for Windows (Bash tool for Claude Code)'
  if (Winget-Install 'Git.Git') { Refresh-Path }
  if (-not (Have 'git')) { Add-Failure 'git' 'Git for Windows install FAILED' }
}

if (-not $SkipClaude) {
  if (Have 'claude') {
    Log "claude present ($(Get-CliVersion 'claude')); checking for an update"
    if ((Invoke-Native 'claude' @('update')) -ne 0) { Add-Failure 'claude' "'claude update' failed" }
  } else {
    Log 'installing Claude Code (native installer, auto-updates itself)'
    $rc = Invoke-Installer 'https://claude.ai/install.ps1'
    if ($env:USERPROFILE) { Add-UserPath (Join-Path $env:USERPROFILE '.local\bin') }   # the installer puts claude.exe here; make sure new terminals find it
    Refresh-Path
    if (-not (Have 'claude')) { Add-Failure 'claude' "Claude Code install FAILED (installer exit $rc; https://claude.ai/install.ps1)" }
  }
}
if (-not $SkipCodex) {
  if (Have 'codex') {
    Log "codex present ($(Get-CliVersion 'codex')); checking for an update"
    if ((Invoke-Native 'codex' @('update')) -ne 0) { Add-Failure 'codex' "'codex update' failed" }
  } else {
    Log 'installing Codex CLI (official installer, self-updates with "codex update")'
    $env:CODEX_NON_INTERACTIVE = '1'
    $rc = Invoke-Installer 'https://chatgpt.com/codex/install.ps1'
    Refresh-Path
    if ($env:LOCALAPPDATA) {
      $bin = Join-Path $env:LOCALAPPDATA 'Programs\OpenAI\Codex\bin'
      if (-not (Have 'codex') -and (Test-Path (Join-Path $bin 'codex.exe'))) { Add-UserPath $bin }
    }
    if (-not (Have 'codex')) {
      Write-Warning "Codex installer failed (exit $rc); falling back to npm"
      if (-not (Have 'npm') -and -not $SkipNode) { [void](Install-Node) }
      if (-not (Have 'npm')) { Add-Failure 'codex' 'Codex install FAILED: the installer failed and npm is not available' }
      elseif (-not (Npm-Global '@openai/codex@latest')) { Add-Failure 'codex' 'Codex npm install FAILED' }
      else { Refresh-Path; if (-not (Have 'codex')) { Add-Failure 'codex' 'Codex installed with npm, but codex is not on PATH' } }
    }
  }
}
if (-not $SkipGemini) {
  if ((Get-NodeMajor) -lt 20 -or -not (Have 'npm')) { Add-Failure 'gemini' 'Gemini CLI needs Node.js 20+ and npm; not installed' }
  else {
    Log 'installing/updating Gemini CLI (npm)'
    if (-not (Npm-Global '@google/gemini-cli@latest')) { Add-Failure 'gemini' 'Gemini CLI npm install FAILED' }
    else { Refresh-Path; if (-not (Have 'gemini')) { Add-Failure 'gemini' 'Gemini CLI installed, but gemini is not on PATH' } }
  }
}
# Antigravity CLI (agy), Google's terminal agent for personal Google accounts since Gemini CLI stopped
# serving them on 2026-06-18: agy.exe in %LOCALAPPDATA%\agy\bin. Google's installer checks the download's
# SHA-512, then runs `agy install` for the PATH; it stops, changing nothing, when agy.exe already exists
# there, so a rerun updates with `agy update`. Add-UserPath makes sure new terminals find it either way.
if (-not $SkipAgy) {
  if (Have 'agy') {
    Log "agy present ($(Get-CliVersion 'agy')); checking for an update"
    if ((Invoke-Native 'agy' @('update')) -ne 0) { Add-Failure 'agy' "'agy update' failed" }
  } else {
    Log 'installing Antigravity CLI (agy; official installer, updates itself)'
    $rc = Invoke-Installer 'https://antigravity.google/cli/install.ps1'
    # LOCALAPPDATA can be unset (some SSH and service sessions): ask .NET, then fall back to the profile.
    $localApp = $env:LOCALAPPDATA
    if (-not $localApp) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
    if (-not $localApp -and $env:USERPROFILE) { $localApp = Join-Path $env:USERPROFILE 'AppData\Local' }
    if ($localApp) { Add-UserPath (Join-Path $localApp 'agy\bin') }
    Refresh-Path
    if ($rc -ne 0 -or -not (Have 'agy')) { Add-Failure 'agy' "Antigravity CLI install FAILED (installer exit $rc; https://antigravity.google/cli/install.ps1)" }
  }
}

# Hugging Face CLI through its official installer: a venv in %USERPROFILE%\.hf-cli, hf.exe copied to
# %USERPROFILE%\.local\bin. The installer also runs `hf skills add hf-cli --global`: the hf-cli agent
# skill lands in ~\.agents\skills (Codex, Gemini) and ~\.claude\skills (Claude Code; a copy when
# symlinks need Developer Mode), so there is no separate skill step, and `hf update` refreshes it.
# winget's Python.Python.3.13 sets PrependPath=1, so the installer's child PowerShell finds python.
if (-not $SkipHf) {
  if (Have 'hf') {
    Log "hf present ($(Get-CliVersion 'hf')); checking for an update"
    if ((Invoke-Native 'hf' @('update')) -ne 0) { Add-Failure 'hf' "'hf update' failed" }
    # hf update never re-adds a skill that was skipped or removed; a pip install never had it.
    if (-not (Test-Path (Join-Path $env:USERPROFILE '.agents\skills\hf-cli'))) { Write-Warning 'the hf-cli agent skill is not installed; add it with: hf skills add --global' }
  } else {
    if (-not (Test-Python)) {
      Log 'installing Python 3.13 (the hf installer needs 3.10+)'
      if (Winget-Install 'Python.Python.3.13') { Refresh-Path }
    }
    if (-not (Test-Python)) { Add-Failure 'hf' 'hf needs Python 3.10+ (py -3 or python on PATH): install it and rerun' }
    else {
      Log 'installing Hugging Face CLI (official installer; also installs the hf-cli agent skill)'
      # -NoModifyPath: Add-UserPath owns the user PATH, as for Claude Code.
      $rc = Invoke-Installer 'https://hf.co/cli/install.ps1' '-NoModifyPath'
      if ($env:USERPROFILE) { Add-UserPath (Join-Path $env:USERPROFILE '.local\bin') }
      Refresh-Path
      if ($rc -ne 0 -or -not (Have 'hf')) { Add-Failure 'hf' "hf install FAILED (installer exit $rc; https://hf.co/cli/install.ps1 needs Python 3.10+ and access to hf.co and pypi.org)" }
    }
  }

  # Validate user entries without logging config contents, which may hold credentials.
  $hfUrl = 'https://huggingface.co/mcp'
  $hfDeny = 'hf_jobs', 'create_repo', 'dynamic_space', 'hf_sandbox', 'hf_sandbox_exec', 'hf_sandbox_fs'
  if (-not $SkipCodex -and (Have 'codex')) { Register-CodexHf }
  if (-not $SkipGemini -and (Have 'gemini')) {
    $state = Get-HfClientState 'gemini'
    if ($state -eq 0) { Log 'gemini: compatible user huggingface MCP server already configured; left as is' }
    elseif ($state -eq 3) {
      # Add-GeminiHf joins the folder names with Join-Path before its own try. A folder that cmdlet
      # cannot take would end the whole run here; it is recorded as "could not create" instead.
      $rc = try { Add-GeminiHf } catch { 1 }
      if ($rc -eq 0 -and (Get-HfClientState 'gemini') -eq 0) { Log 'gemini: created user settings with the huggingface MCP server' }
      elseif ($rc -eq 4) { Add-Failure 'hf-mcp-gemini' 'gemini: huggingface entry not added (manual step above)' }
      else { Add-Failure 'hf-mcp-gemini' 'gemini: could not create user settings' }
    } else { Add-Failure 'hf-mcp-gemini' 'gemini: user settings need manual review (commented/unsupported JSON, a repeated key, a wrongly shaped entry, an incompatible URL, missing blocked tools, a settings file that cannot be read, or a settings folder that is not a full path); left unchanged' }
  }
  if ($WithClaudeHfMcp -and -not $SkipClaude -and (Have 'claude')) {
    $state = Get-HfClientState 'claude'
    if ($state -eq 0) { Log 'claude: compatible user huggingface MCP server already configured; left as is' }
    elseif ($state -eq 3) {
      $r = Invoke-Captured 'claude' @('mcp', 'add', '--scope', 'user', '--transport', 'http', 'huggingface', "$($hfUrl)?login")
      if ($r.Code -eq 0 -and (Get-HfClientState 'claude') -eq 0) { Log 'claude: added the user huggingface MCP server' }
      else { Add-Failure 'hf-mcp-claude' 'claude: Hugging Face MCP registration failed; check user settings' }
    } else { Add-Failure 'hf-mcp-claude' 'claude: user settings or the existing huggingface URL could not be validated; left unchanged' }
    Log 'claude: verify account MCP tool restrictions before use; registration does not apply per-tool blocks'
  }
}
Refresh-Path

Log "versions on ${env:COMPUTERNAME}:"
$skipped = @{ node = $SkipNode; claude = $SkipClaude; codex = $SkipCodex; gemini = $SkipGemini; agy = $SkipAgy; hf = $SkipHf }
foreach ($c in 'node', 'claude', 'codex', 'gemini', 'agy', 'hf') {
  if (Have $c) { $v = Get-CliVersion $c } elseif ($skipped[$c]) { $v = 'not installed (skipped)' } else { $v = 'MISSING' }
  Write-Host ("  {0,-7} {1}" -f $c, $v)
}
@'

Sign in once per machine, per user (open a NEW terminal first so PATH is fresh). Never type a token
or key into a command line: PowerShell keeps every command in its history file. The routes below
read it with Read-Host -AsSecureString, and it lasts for that window only.
  claude   run `claude` (or `claude auth login`). A browser opens; over SSH press `c` to copy the
           URL, open it on any machine, then paste the code back at "Paste code here if prompted".
           No browser anywhere: `claude setup-token` on any machine with a browser prints a one-year
           token (Pro/Max/Team/Enterprise; model requests only), then here:
           $env:CLAUDE_CODE_OAUTH_TOKEN = [Net.NetworkCredential]::new('', (Read-Host 'token' -AsSecureString)).Password
           Keeping it past this window means a file outside the repo that only this user can read, and
           only Sanjay decides that; prefer the browser sign-in, which Claude Code stores by itself.
           check:  claude auth status     install health:  claude doctor
           (If ANTHROPIC_API_KEY is set, Claude Code bills that key instead of the subscription: remove it here.)
  codex    run `codex login` (browser). Over SSH: `codex login --device-auth` (turn on device-code
           sign-in under ChatGPT Settings > Security first), or forward the callback port from the
           machine with the browser:  ssh -L 1455:localhost:1455 <this-host>  then `codex login`.
           API key:  [Net.NetworkCredential]::new('', (Read-Host 'key' -AsSecureString)).Password | codex login --with-api-key
           (setting OPENAI_API_KEY on its own is not a login)
           check:  codex login status     credentials: %USERPROFILE%\.codex\auth.json
  gemini   run `gemini` and choose "Sign in with Google". Over SSH (with a terminal: ssh -t) set
           $env:NO_BROWSER = 'true'  first and paste the code back within 5 minutes.
           Google Workspace account (not personal Gmail): first
           $env:GOOGLE_CLOUD_PROJECT = '<project-id>'; personal Gmail must leave it unset.
           "no longer supported for Gemini Code Assist for individuals": that account's free tier is
           closed to Gemini CLI; the way in (API key, paid Workspace project, or agy below) is Sanjay's call.
           API key instead (this window only; https://aistudio.google.com/app/apikey):
           $env:GEMINI_API_KEY = [Net.NetworkCredential]::new('', (Read-Host 'key' -AsSecureString)).Password
  agy      Antigravity CLI. Run `agy` and sign in with the Google account: a browser opens. Over SSH
           (ssh -t) it prints a URL instead: open it on any machine, then paste the code the page shows
           back here. The sign-in is kept in the OS keyring.
           API key instead: "modelProvider": "gemini" in %USERPROFILE%\.gemini\antigravity-cli\settings.json,
           and $env:GEMINI_API_KEY from the hidden prompt above (agy reads no other key variable).
           check:  agy -p "hi"     (signed in, it answers; if not, it prints "Authentication required"
                   and a sign-in URL, waits 60 seconds for the code, then exits 1)
           Leave "Use AI Credits" (useG1Credits in that settings.json) off, so agy never spends the
           account's purchased AI credits when the plan's quota runs out.
  hf       run `hf auth login` (over SSH: ssh -t). "Log in with your browser" prints a URL and a code:
           open the URL on any machine and enter the code. "Paste an access token" reads a token at a
           hidden prompt: make one per machine at https://huggingface.co/settings/tokens > New token,
           role Read (all that downloads and the MCP server need; never Write).
           check:  hf auth whoami     ($env:HF_TOKEN, when set, overrides the stored login)
  HF MCP   codex   codex mcp login huggingface   (over SSH: ssh -t, add --no-browser, open the URL on
                   any machine, paste the redirect URL back)
           gemini  sends $env:HF_TOKEN as its bearer token. Give it to one Gemini run, from a hidden prompt:
                   $env:HF_TOKEN = [Net.NetworkCredential]::new('', (Read-Host 'HF token' -AsSecureString)).Password; try { gemini } finally { Remove-Item Env:HF_TOKEN }
                   Never run `gemini mcp add` or `gemini mcp remove` with HF_TOKEN set: they save
                   every ${VAR} in its settings file as the value, this token included.
                   Gemini loads MCP servers only in folders it trusts (it asks on the first run there).
           agy     not registered by this script: `agy mcp add` has no per-tool block, so Jobs and
                   Sandboxes could not be kept out, and Google does not document ${VAR} in its headers.
           claude  the account's Hugging Face connector comes with the claude.ai login (/mcp lists it).
                   Signed in with setup-token or an API key? Rerun this script with -WithClaudeHfMcp,
                   then  claude mcp login huggingface   (--no-browser over SSH)
           Which tools every client sees is set per account at https://huggingface.co/settings/mcp:
           keep Jobs, Contribute Repos, Sandboxes and Dynamic Spaces off (they create repos, run code
           or can spend credits).
'@ | Write-Host
# npm puts gemini.ps1 (and codex.ps1) next to gemini.cmd, and PowerShell picks the .ps1, which the
# default policy for Windows clients (Restricted) refuses to run. This run has its own Bypass.
$policy = 'Restricted'
foreach ($s in 'MachinePolicy', 'UserPolicy', 'CurrentUser', 'LocalMachine') {
  $p = "$(Get-ExecutionPolicy -Scope $s)"; if ($p -ne 'Undefined') { $policy = $p; break }
}
if ($policy -eq 'Restricted' -or $policy -eq 'AllSigned') {
  Write-Host @"
  note     PowerShell windows on this PC run no scripts (execution policy $policy), and npm's gemini.ps1
           is one. In PowerShell type gemini.cmd (and codex.cmd if Codex came from npm); cmd.exe finds
           gemini as is, and over SSH use: ssh -t <this-host> gemini.cmd. Set-ExecutionPolicy -Scope
           CurrentUser RemoteSigned would fix it for this user, but it is a security setting: Sanjay's yes first.
"@
}
if ($Failed.Count) { Write-Host "INSTALL INCOMPLETE on ${env:COMPUTERNAME}, failed: $($Failed -join ' ')"; exit 1 }
Write-Host "INSTALL OK on ${env:COMPUTERNAME}"
exit 0
