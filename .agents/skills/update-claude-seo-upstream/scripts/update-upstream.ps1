[CmdletBinding()]
param(
    [ValidateSet('Check', 'Apply', 'Rollback')]
    [string]$Action = 'Check',

    [string]$TargetTag = '',

    [string]$ExpectedCommit = '',

    [switch]$UseWorktree,

    [switch]$Merge,

    [string]$WorktreePath = '',

    [switch]$SkipBrowser,

    [switch]$ForceRuntimeSetup,

    [string]$SmokeTestUrl = '',

    [string]$BackupId = '',

    [switch]$DryRun,

    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:AllowedUntrackedExact = @('GEMINI.md', 'INITIAL_PROMPT.md')
$script:ProtectedSkillName = 'update-claude-seo-upstream'
$script:UpstreamTagPrefix = 'refs/claude-seo/upstream-tags/'
$script:KeyFileSpecs = @(
    @{ Name = 'CHANGELOG.md'; IsPrefix = $false },
    @{ Name = 'AGENTS.md'; IsPrefix = $false },
    @{ Name = 'CLAUDE.md'; IsPrefix = $false },
    @{ Name = 'requirements.txt'; IsPrefix = $false },
    @{ Name = 'scripts/runtime.py'; IsPrefix = $false },
    @{ Name = 'hooks/'; IsPrefix = $true },
    @{ Name = 'docs/COMMANDS.md'; IsPrefix = $false },
    @{ Name = 'skills/'; IsPrefix = $true }
)

function Write-LogInfo {
    param([string]$Message)
    if (-not $Json) {
        Write-Host $Message
    }
}

function Write-LogWarn {
    param([string]$Message)
    if (-not $Json) {
        Write-Host "[WARN] $Message" -ForegroundColor Yellow
    }
}

function Write-Utf8NoBomFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        [void](New-Item -ItemType Directory -Path $parent -Force)
    }
    [System.IO.File]::WriteAllText($Path, $Content, $script:Utf8NoBom)
}

function Read-Utf8File {
    param([Parameter(Mandatory = $true)][string]$Path)
    return [System.IO.File]::ReadAllText($Path, $script:Utf8NoBom)
}

function ConvertTo-AsciiJson {
    param([Parameter(Mandatory = $true)][object]$InputObject)
    $raw = $InputObject | ConvertTo-Json -Depth 12
    $sb = New-Object System.Text.StringBuilder($raw.Length)
    foreach ($ch in $raw.ToCharArray()) {
        $code = [int]$ch
        if ($code -le 127) {
            [void]$sb.Append($ch)
        } else {
            [void]$sb.AppendFormat('\u{0:x4}', $code)
        }
    }
    return $sb.ToString()
}

function Get-PropValue {
    param(
        [object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [object]$Default = $null
    )
    if ($null -eq $Object) {
        return $Default
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $Default
}

function To-StringArray {
    param([object]$Items)
    $list = New-Object System.Collections.Generic.List[string]
    if ($null -ne $Items) {
        foreach ($item in @($Items)) {
            if ($null -ne $item) {
                $s = [string]$item
                if ($s.Length -gt 0) {
                    $list.Add($s)
                }
            }
        }
    }
    return ,([string[]]$list.ToArray())
}

function Format-NativeArgument {
    param([AllowEmptyString()][string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) {
        return '""'
    }
    if ($Arg -notmatch '[\s"]') {
        return $Arg
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            if ($backslashes -gt 0) {
                [void]$sb.Append(('\' * ($backslashes * 2)))
                $backslashes = 0
            }
            [void]$sb.Append('\"')
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append(('\' * $backslashes))
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append(('\' * ($backslashes * 2)))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Format-NativeArguments {
    param([string[]]$ArgList = @())
    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($ArgList)) {
        $quoted.Add((Format-NativeArgument -Arg $item))
    }
    return ($quoted -join ' ')
}

function Invoke-NativeCommand {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkingDirectory = '',
        [hashtable]$EnvOverrides = @{},
        [int]$TimeoutMs = 300000
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = Format-NativeArguments -ArgList $Arguments
    if ($WorkingDirectory) {
        $psi.WorkingDirectory = $WorkingDirectory
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8NoBom
    $psi.StandardErrorEncoding = $script:Utf8NoBom

    foreach ($key in $EnvOverrides.Keys) {
        $psi.EnvironmentVariables[$key] = [string]$EnvOverrides[$key]
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try {
                $proc.Kill()
            } catch {
            }
            return [pscustomobject]@{
                ExitCode = -1
                TimedOut = $true
                Stdout   = ''
                Stderr   = "Process timed out after $TimeoutMs ms: $FilePath"
            }
        }
        $proc.WaitForExit()
        [System.Threading.Tasks.Task]::WaitAll(@($outTask, $errTask))
        return [pscustomobject]@{
            ExitCode = $proc.ExitCode
            TimedOut = $false
            Stdout   = $outTask.Result
            Stderr   = $errTask.Result
        }
    } finally {
        $proc.Dispose()
    }
}

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string[]]$GitArgs,
        [int]$TimeoutMs = 120000
    )
    $allArgs = @('-C', $RepoDir, '-c', 'core.quotepath=false') + @($GitArgs)
    $envMap = @{
        'GIT_TERMINAL_PROMPT' = '0'
        'GCM_INTERACTIVE'     = 'never'
    }
    return Invoke-NativeCommand -FilePath 'git' -Arguments $allArgs -WorkingDirectory $RepoDir -EnvOverrides $envMap -TimeoutMs $TimeoutMs
}

function Try-ParseJson {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    try {
        return ($Text | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-PluginVersionFromJsonText {
    param([string]$Text)
    $obj = Try-ParseJson -Text $Text
    $ver = Get-PropValue -Object $obj -Name 'version' -Default $null
    if ($ver -is [string] -and $ver.Trim().Length -gt 0) {
        return $ver.Trim()
    }
    return 'unknown'
}

function Get-CurrentPluginVersion {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $manifest = Join-Path (Join-Path $RepoDir '.claude-plugin') 'plugin.json'
    if (Test-Path -LiteralPath $manifest -PathType Leaf) {
        return Get-PluginVersionFromJsonText -Text (Read-Utf8File -Path $manifest)
    }
    return 'unknown'
}

function Get-TargetPluginVersion {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$CommitSha
    )
    $res = Invoke-Git -RepoDir $RepoDir -GitArgs @('show', "${CommitSha}:.claude-plugin/plugin.json")
    if ($res.ExitCode -eq 0) {
        return Get-PluginVersionFromJsonText -Text $res.Stdout
    }
    return 'unknown'
}

function Test-RepoRootValid {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $missing = New-Object System.Collections.Generic.List[string]
    $gitPath = Join-Path $RepoDir '.git'
    $pluginJson = Join-Path (Join-Path $RepoDir '.claude-plugin') 'plugin.json'
    $runtimePy = Join-Path (Join-Path $RepoDir 'scripts') 'runtime.py'
    if (-not (Test-Path -LiteralPath $gitPath)) {
        $missing.Add('.git')
    }
    if (-not (Test-Path -LiteralPath $pluginJson -PathType Leaf)) {
        $missing.Add('.claude-plugin\plugin.json')
    }
    if (-not (Test-Path -LiteralPath $runtimePy -PathType Leaf)) {
        $missing.Add('scripts\runtime.py')
    }
    return [pscustomobject]@{
        Valid   = ($missing.Count -eq 0)
        Missing = [string[]]$missing.ToArray()
    }
}

function Test-PythonCandidate {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [string[]]$BaseArgs = @(),
        [Parameter(Mandatory = $true)][string]$RepoVenvPrefix,
        [switch]$AllowUnboundedUpper
    )
    $cmd = Get-Command -Name $Exe -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        return $null
    }

    $probeCode = if ($AllowUnboundedUpper) {
        "import sys; print(sys.executable); print('%d.%d.%d' % sys.version_info[:3]); raise SystemExit(0 if sys.version_info[:2] >= (3, 11) else 1)"
    } else {
        "import sys; print(sys.executable); print('%d.%d.%d' % sys.version_info[:3]); raise SystemExit(0 if (3, 11) <= sys.version_info[:2] <= (3, 14) else 1)"
    }

    $res = Invoke-NativeCommand -FilePath $cmd.Source -Arguments (@($BaseArgs) + @('-c', $probeCode)) -TimeoutMs 15000
    $combined = ($res.Stdout + "`n" + $res.Stderr).Trim()
    if ($combined -match 'Microsoft Store|WindowsApps|App execution alias|was not found') {
        return $null
    }
    if ($res.ExitCode -ne 0) {
        return $null
    }

    $lines = @($res.Stdout -split "\r?\n" | Where-Object { $_.Trim().Length -gt 0 })
    if ($lines.Count -lt 2) {
        return $null
    }
    $resolvedExe = [System.IO.Path]::GetFullPath($lines[0].Trim())
    $verString = $lines[1].Trim()
    if ($resolvedExe.StartsWith($RepoVenvPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }

    return [pscustomobject]@{
        Command        = $Exe
        LauncherPath   = $cmd.Source
        Args           = [string[]]$BaseArgs
        Executable     = $resolvedExe
        Version        = $verString
    }
}

function Resolve-PythonLauncher {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $venvPrefix = [System.IO.Path]::GetFullPath((Join-Path $RepoDir '.venv')).TrimEnd('\') + '\'

    if ($env:CLAUDE_SEO_PYTHON) {
        $override = Test-PythonCandidate -Exe $env:CLAUDE_SEO_PYTHON -BaseArgs @() -RepoVenvPrefix $venvPrefix -AllowUnboundedUpper
        if ($null -ne $override) {
            return $override
        }
        return $null
    }

    $candidates = @(
        @{ Exe = 'python'; Args = @() },
        @{ Exe = 'py'; Args = @('-3') },
        @{ Exe = 'python3'; Args = @() }
    )
    for ($minor = 14; $minor -ge 11; $minor--) {
        $candidates += @{ Exe = 'py'; Args = @("-3.$minor") }
        $candidates += @{ Exe = "python3.$minor"; Args = @() }
    }

    foreach ($cand in $candidates) {
        $found = Test-PythonCandidate -Exe $cand.Exe -BaseArgs $cand.Args -RepoVenvPrefix $venvPrefix
        if ($null -ne $found) {
            return $found
        }
    }
    foreach ($cand in $candidates) {
        $found = Test-PythonCandidate -Exe $cand.Exe -BaseArgs $cand.Args -RepoVenvPrefix $venvPrefix -AllowUnboundedUpper
        if ($null -ne $found) {
            return $found
        }
    }
    return $null
}

function Get-VenvLockProcesses {
    param([string[]]$VenvDirs)
    $prefixes = New-Object System.Collections.Generic.List[string]
    foreach ($dir in @($VenvDirs)) {
        if (-not [string]::IsNullOrWhiteSpace($dir)) {
            $full = [System.IO.Path]::GetFullPath($dir).TrimEnd('\') + '\'
            if (-not $prefixes.Contains($full)) {
                $prefixes.Add($full)
            }
        }
    }
    $locks = New-Object System.Collections.Generic.List[object]
    $seenPids = New-Object System.Collections.Generic.HashSet[int]

    if ($prefixes.Count -eq 0) {
        return ,@()
    }

    try {
        $cimProcs = Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue
        foreach ($p in @($cimProcs)) {
            $procPid = [int]$p.ProcessId
            $exe = [string]$p.ExecutablePath
            $cmdLine = [string]$p.CommandLine
            $procName = [string]$p.Name
            $matchedReason = $null

            if ($exe) {
                foreach ($pref in $prefixes) {
                    if ($exe.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $matchedReason = "executable_in_venv"
                        break
                    }
                }
            }
            if (-not $matchedReason -and $cmdLine -and ($procName -match '^(python|py|pip|pytest|playwright|uv)')) {
                foreach ($pref in $prefixes) {
                    if ($cmdLine.IndexOf($pref, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        $matchedReason = "cmdline_in_venv"
                        break
                    }
                }
            }
            if ($matchedReason -and $seenPids.Add($procPid)) {
                $locks.Add([pscustomobject]@{
                    pid             = $procPid
                    name            = $procName
                    executable_path = $exe
                    reason          = $matchedReason
                })
            }
        }
    } catch {
    }

    try {
        $psProcs = Get-Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessName -match '^(python|py|pip|pytest|playwright|chromium|chrome|uv)'
        }
        foreach ($p in @($psProcs)) {
            if ($seenPids.Contains([int]$p.Id)) {
                continue
            }
            $matchedPath = $null
            try {
                if ($p.Path) {
                    foreach ($pref in $prefixes) {
                        if ($p.Path.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $matchedPath = $p.Path
                            break
                        }
                    }
                }
            } catch {
            }
            if (-not $matchedPath) {
                try {
                    foreach ($mod in @($p.Modules)) {
                        $fn = [string]$mod.FileName
                        if ($fn) {
                            foreach ($pref in $prefixes) {
                                if ($fn.StartsWith($pref, [System.StringComparison]::OrdinalIgnoreCase)) {
                                    $matchedPath = $fn
                                    break
                                }
                            }
                        }
                        if ($matchedPath) { break }
                    }
                } catch {
                }
            }
            if ($matchedPath -and $seenPids.Add([int]$p.Id)) {
                $locks.Add([pscustomobject]@{
                    pid             = [int]$p.Id
                    name            = $p.ProcessName
                    executable_path = $matchedPath
                    reason          = "loaded_module_in_venv"
                })
            }
        }
    } catch {
    }

    return ,@($locks.ToArray())
}

function Invoke-Preflight {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [string[]]$ExtraVenvDirs = @()
    )
    $repoCheck = Test-RepoRootValid -RepoDir $RepoDir
    $gitCmd = Get-Command -Name 'git' -ErrorAction SilentlyContinue
    $gitAvailable = ($null -ne $gitCmd)

    $pyLauncher = Resolve-PythonLauncher -RepoDir $RepoDir
    $venvDirs = New-Object System.Collections.Generic.List[string]
    if (-not $UseWorktree) {
        $venvDirs.Add((Join-Path $RepoDir '.venv'))
    }
    if ($env:CLAUDE_SEO_DATA_DIR) {
        $venvDirs.Add((Join-Path $env:CLAUDE_SEO_DATA_DIR '.venv'))
    }
    foreach ($extra in @($ExtraVenvDirs)) {
        if (-not [string]::IsNullOrWhiteSpace($extra)) {
            $venvDirs.Add($extra)
        }
    }
    $venvLocks = Get-VenvLockProcesses -VenvDirs ([string[]]$venvDirs.ToArray())

    return [pscustomobject]@{
        RepoValid      = $repoCheck.Valid
        MissingRepo    = $repoCheck.Missing
        GitAvailable   = $gitAvailable
        PythonLauncher = $pyLauncher
        VenvLocks      = $venvLocks
        Summary        = [pscustomobject]@{
            repo_valid        = $repoCheck.Valid
            missing_paths     = $repoCheck.Missing
            git_available     = $gitAvailable
            python_found      = ($null -ne $pyLauncher)
            python_launcher   = if ($pyLauncher) { (@($pyLauncher.Command) + @($pyLauncher.Args)) -join ' ' } else { $null }
            python_executable = if ($pyLauncher) { $pyLauncher.Executable } else { $null }
            python_version    = if ($pyLauncher) { $pyLauncher.Version } else { $null }
            venv_locks        = $venvLocks
        }
    }
}

function Test-AllowedUntrackedPath {
    param([Parameter(Mandatory = $true)][string]$RelPath)
    $norm = $RelPath.Replace('\', '/').TrimEnd('/')
    if ($norm -in $script:AllowedUntrackedExact) {
        return $true
    }
    if ($norm -eq '.agents' -or $norm.StartsWith('.agents/', [System.StringComparison]::Ordinal)) {
        return $true
    }
    return $false
}

function Get-RepoCleanliness {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $dirtyTracked = New-Object System.Collections.Generic.List[string]
    $unknownUntracked = New-Object System.Collections.Generic.List[string]

    $res = Invoke-Git -RepoDir $RepoDir -GitArgs @('status', '--porcelain=v1', '-uall', '-z')
    if ($res.ExitCode -ne 0) {
        throw "git status failed: $($res.Stderr)"
    }

    $tokens = $res.Stdout.Split([char]0)
    $i = 0
    while ($i -lt $tokens.Length) {
        $entry = $tokens[$i]
        $i++
        if ([string]::IsNullOrEmpty($entry)) {
            continue
        }
        if ($entry.Length -lt 4) {
            continue
        }
        $xy = $entry.Substring(0, 2)
        $pathPart = $entry.Substring(3)
        if ($xy[0] -eq 'R' -or $xy[0] -eq 'C') {
            if ($i -lt $tokens.Length) {
                $i++
            }
        }
        if ($xy -eq '??') {
            if (-not (Test-AllowedUntrackedPath -RelPath $pathPart)) {
                $unknownUntracked.Add($pathPart)
            }
        } elseif ($xy -ne '!!') {
            $dirtyTracked.Add("$xy $pathPart")
        }
    }

    $inRepoShopifyEnv = Test-Path -LiteralPath (Join-Path $RepoDir '.shopify-env') -PathType Leaf

    return [pscustomobject]@{
        DirtyTracked      = [string[]]$dirtyTracked.ToArray()
        UnknownUntracked  = [string[]]$unknownUntracked.ToArray()
        InRepoShopifyEnv  = $inRepoShopifyEnv
    }
}

function Get-GitHeadInfo {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $headRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-parse', 'HEAD')
    if ($headRes.ExitCode -ne 0) {
        throw "git rev-parse HEAD failed: $($headRes.Stderr)"
    }
    $headSha = $headRes.Stdout.Trim()

    $shortRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-parse', '--short', 'HEAD')
    $headShort = if ($shortRes.ExitCode -eq 0) { $shortRes.Stdout.Trim() } else { $headSha.Substring(0, [Math]::Min(7, $headSha.Length)) }

    $branchRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('symbolic-ref', '--quiet', '--short', 'HEAD')
    $branch = if ($branchRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($branchRes.Stdout)) {
        $branchRes.Stdout.Trim()
    } else {
        'DETACHED'
    }

    return [pscustomobject]@{
        Head      = $headSha
        HeadShort = $headShort
        Branch    = $branch
    }
}

function Get-HighestReleaseTag {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $tagRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('for-each-ref', '--format=%(refname:lstrip=3)', $script:UpstreamTagPrefix)
    if ($tagRes.ExitCode -ne 0) {
        throw "Could not list upstream release tags: $($tagRes.Stderr)"
    }
    $best = $null
    foreach ($line in @($tagRes.Stdout -split "\r?\n")) {
        $t = $line.Trim()
        if ($t -match '^v(\d+)\.(\d+)\.(\d+)$') {
            $maj = [int]$Matches[1]
            $min = [int]$Matches[2]
            $pat = [int]$Matches[3]
            $isBetter = $false
            if ($null -eq $best) {
                $isBetter = $true
            } elseif ($maj -gt $best.Major) {
                $isBetter = $true
            } elseif ($maj -eq $best.Major -and $min -gt $best.Minor) {
                $isBetter = $true
            } elseif ($maj -eq $best.Major -and $min -eq $best.Minor -and $pat -gt $best.Patch) {
                $isBetter = $true
            }
            if ($isBetter) {
                $best = [pscustomobject]@{
                    Tag   = $t
                    Major = $maj
                    Minor = $min
                    Patch = $pat
                }
            }
        }
    }
    if ($null -eq $best) {
        return $null
    }
    return $best.Tag
}

function Resolve-TargetRef {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [string]$RequestedTag = ''
    )
    $refLabel = $RequestedTag.Trim()
    if ([string]::IsNullOrWhiteSpace($refLabel)) {
        $refLabel = Get-HighestReleaseTag -RepoDir $RepoDir
        if ([string]::IsNullOrWhiteSpace($refLabel)) {
            return [pscustomobject]@{
                Resolved    = $false
                TargetTag   = $null
                CheckoutRef = $null
                Commit      = $null
                CommitShort = $null
                Error       = 'No cached upstream release tags found. Run Check without -DryRun to fetch them.'
            }
        }
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $branchLabel = $refLabel -creplace '^(refs/remotes/)?upstream/', ''
    if ($refLabel -match '^v\d+\.\d+\.\d+$') {
        $candidates.Add("$($script:UpstreamTagPrefix)$refLabel")
    } else {
        $candidates.Add("refs/remotes/upstream/$branchLabel")
    }

    foreach ($cand in $candidates) {
        $revRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-parse', '--verify', '--quiet', "$cand^{commit}")
        if ($revRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($revRes.Stdout)) {
            $commit = $revRes.Stdout.Trim()
            $shortRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-parse', '--short', $commit)
            $short = if ($shortRes.ExitCode -eq 0) { $shortRes.Stdout.Trim() } else { $commit.Substring(0, [Math]::Min(7, $commit.Length)) }
            return [pscustomobject]@{
                Resolved    = $true
                TargetTag   = $refLabel
                CheckoutRef = $commit
                Commit      = $commit
                CommitShort = $short
                Error       = $null
            }
        }
    }

    return [pscustomobject]@{
        Resolved    = $false
        TargetTag   = $refLabel
        CheckoutRef = $null
        Commit      = $null
        CommitShort = $null
        Error       = "Could not resolve target ref '$refLabel'."
    }
}

function Get-SkillTreeMap {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$CommitSha
    )
    $map = @{}
    $res = Invoke-Git -RepoDir $RepoDir -GitArgs @('ls-tree', '-d', "${CommitSha}:skills")
    if ($res.ExitCode -ne 0) {
        return $map
    }
    foreach ($line in @($res.Stdout -split "\r?\n")) {
        if ($line -match '^\d+\s+tree\s+([0-9a-fA-F]+)\t(.+)$') {
            $sha = $Matches[1]
            $name = $Matches[2].Trim()
            if ($name) {
                $map[$name] = $sha
            }
        }
    }
    return $map
}

function Get-SkillDelta {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$FromCommit,
        [Parameter(Mandatory = $true)][string]$ToCommit
    )
    $added = New-Object System.Collections.Generic.List[string]
    $removed = New-Object System.Collections.Generic.List[string]
    $modified = New-Object System.Collections.Generic.List[string]

    if ($FromCommit -eq $ToCommit) {
        return [pscustomobject]@{
            Added    = @()
            Removed  = @()
            Modified = @()
        }
    }

    $fromMap = Get-SkillTreeMap -RepoDir $RepoDir -CommitSha $FromCommit
    $toMap = Get-SkillTreeMap -RepoDir $RepoDir -CommitSha $ToCommit

    foreach ($name in ($toMap.Keys | Sort-Object)) {
        if (-not $fromMap.ContainsKey($name)) {
            $added.Add($name)
        } elseif ($fromMap[$name] -ne $toMap[$name]) {
            $modified.Add($name)
        }
    }
    foreach ($name in ($fromMap.Keys | Sort-Object)) {
        if (-not $toMap.ContainsKey($name)) {
            $removed.Add($name)
        }
    }

    return [pscustomobject]@{
        Added    = [string[]]$added.ToArray()
        Removed  = [string[]]$removed.ToArray()
        Modified = [string[]]$modified.ToArray()
    }
}

function Get-TargetDiffSummary {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$FromCommit,
        [Parameter(Mandatory = $true)][string]$ToCommit
    )
    $keyFiles = New-Object System.Collections.Generic.List[string]
    $reqChanged = $false

    if ($FromCommit -ne $ToCommit) {
        $diffRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('diff', '--name-only', $FromCommit, $ToCommit)
        if ($diffRes.ExitCode -eq 0) {
            $changedPaths = @($diffRes.Stdout -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
            foreach ($spec in $script:KeyFileSpecs) {
                $matched = $false
                foreach ($p in $changedPaths) {
                    if ($spec.IsPrefix) {
                        if ($p.StartsWith($spec.Name, [System.StringComparison]::Ordinal)) {
                            $matched = $true
                            break
                        }
                    } else {
                        if ($p -eq $spec.Name) {
                            $matched = $true
                            break
                        }
                    }
                }
                if ($matched) {
                    $keyFiles.Add($spec.Name)
                    if ($spec.Name -eq 'requirements.txt') {
                        $reqChanged = $true
                    }
                }
            }
        }
    }

    return [pscustomobject]@{
        RequirementsChanged = $reqChanged
        KeyFilesChanged     = [string[]]$keyFiles.ToArray()
    }
}

function Get-ChangelogExcerpt {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$TargetCommit,
        [string]$CurrentPluginVer = 'unknown',
        [string]$TargetPluginVer = 'unknown',
        [int]$MaxLines = 120
    )
    $res = Invoke-Git -RepoDir $RepoDir -GitArgs @('show', "${TargetCommit}:CHANGELOG.md")
    if ($res.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($res.Stdout)) {
        return $null
    }

    $lines = $res.Stdout -split "\r?\n"
    $stopPattern = $null
    if ($CurrentPluginVer -and $CurrentPluginVer -ne 'unknown' -and $CurrentPluginVer -ne $TargetPluginVer) {
        $stopPattern = '^##\s+\[?' + [regex]::Escape($CurrentPluginVer) + '\]?(?:\s|$|-)'
    }

    $selected = New-Object System.Collections.Generic.List[string]
    $seenVersionHeader = $false
    foreach ($line in $lines) {
        if ($selected.Count -ge $MaxLines) {
            break
        }
        if ($stopPattern -and $seenVersionHeader -and ($line -match $stopPattern)) {
            break
        }
        if ($line -match '^##\s+\[?\d+\.\d+\.\d+') {
            $seenVersionHeader = $true
        }
        $selected.Add($line)
    }

    while ($selected.Count -gt 0 -and [string]::IsNullOrWhiteSpace($selected[$selected.Count - 1])) {
        $selected.RemoveAt($selected.Count - 1)
    }
    return ($selected -join "`n")
}

function Get-TargetCollisions {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$TargetCommit,
        [string[]]$UnknownUntracked = @()
    )
    $untrackedCollisions = New-Object System.Collections.Generic.List[string]
    $protectedCollisions = New-Object System.Collections.Generic.List[string]

    if ($null -ne $UnknownUntracked -and @($UnknownUntracked).Count -gt 0) {
        $treeRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('ls-tree', '-r', '--name-only', $TargetCommit)
        if ($treeRes.ExitCode -ne 0) {
            throw "git ls-tree failed for ${TargetCommit}: $($treeRes.Stderr)"
        }
        $targetSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($line in @($treeRes.Stdout -split "\r?\n")) {
            $trimmed = $line.Trim()
            if ($trimmed) {
                [void]$targetSet.Add($trimmed)
            }
        }
        foreach ($u in @($UnknownUntracked)) {
            $norm = $u.Replace('\', '/')
            if ($targetSet.Contains($norm)) {
                $untrackedCollisions.Add($norm)
            }
        }
    }

    $protRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('ls-tree', '-r', '--name-only', $TargetCommit, '--', '.agents', 'GEMINI.md', 'INITIAL_PROMPT.md')
    if ($protRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($protRes.Stdout)) {
        foreach ($line in @($protRes.Stdout -split "\r?\n")) {
            $trimmed = $line.Trim()
            if ($trimmed) {
                $protectedCollisions.Add($trimmed)
            }
        }
    }

    return [pscustomobject]@{
        UntrackedCollisions         = [string[]]$untrackedCollisions.ToArray()
        UpstreamProtectedCollisions = [string[]]$protectedCollisions.ToArray()
    }
}

function Invoke-RuntimeDoctor {
    param(
        [Parameter(Mandatory = $true)][object]$PythonLauncher,
        [Parameter(Mandatory = $true)][string]$TargetRoot
    )
    if ($null -eq $PythonLauncher) {
        return $null
    }
    $runtimePy = Join-Path (Join-Path $TargetRoot 'scripts') 'runtime.py'
    $args = @($PythonLauncher.Args) + @($runtimePy, 'doctor', '--json')
    $res = Invoke-NativeCommand -FilePath $PythonLauncher.LauncherPath -Arguments $args -WorkingDirectory $TargetRoot -TimeoutMs 60000
    $parsed = Try-ParseJson -Text $res.Stdout
    if ($null -eq $parsed) {
        return [pscustomobject]@{
            ready          = $false
            mode           = 'unknown'
            plugin_version = 'unknown'
            python_version = $PythonLauncher.Version
            browser_ready  = $false
            reasons        = @("doctor failed (exit $($res.ExitCode)): $($res.Stderr.Trim())")
            exit_code      = $res.ExitCode
        }
    }
    return [pscustomobject]@{
        ready          = [bool](Get-PropValue -Object $parsed -Name 'ready' -Default $false)
        mode           = [string](Get-PropValue -Object $parsed -Name 'mode' -Default 'unknown')
        plugin_version = [string](Get-PropValue -Object $parsed -Name 'plugin_version' -Default 'unknown')
        python_version = [string](Get-PropValue -Object $parsed -Name 'python_version' -Default 'unknown')
        browser_ready  = [bool](Get-PropValue -Object $parsed -Name 'browser_ready' -Default $false)
        reasons        = To-StringArray -Items (Get-PropValue -Object $parsed -Name 'reasons' -Default @())
        exit_code      = $res.ExitCode
    }
}

function Invoke-RuntimeSetup {
    param(
        [Parameter(Mandatory = $true)][object]$PythonLauncher,
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [switch]$SkipBrowserFlag
    )
    $runtimePy = Join-Path (Join-Path $TargetRoot 'scripts') 'runtime.py'
    $args = @($PythonLauncher.Args) + @($runtimePy, 'setup')
    if ($SkipBrowserFlag) {
        $args += '--skip-browser'
    }
    Write-LogInfo "Running runtime.py setup in $TargetRoot..."
    $res = Invoke-NativeCommand -FilePath $PythonLauncher.LauncherPath -Arguments $args -WorkingDirectory $TargetRoot -TimeoutMs 600000
    return [pscustomobject]@{
        ExitCode = $res.ExitCode
        Stdout   = $res.Stdout
        Stderr   = $res.Stderr
    }
}

function Invoke-RuntimeScriptJson {
    param(
        [Parameter(Mandatory = $true)][object]$PythonLauncher,
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [Parameter(Mandatory = $true)][string]$ScriptName,
        [string[]]$ScriptArgs = @(),
        [int]$TimeoutMs = 120000
    )
    $scriptPath = Join-Path (Join-Path $TargetRoot 'scripts') $ScriptName
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        return [pscustomobject]@{
            present   = $false
            exit_code = $null
            data      = $null
            error     = "Script not present in target tree: scripts/$ScriptName"
        }
    }
    $runtimePy = Join-Path (Join-Path $TargetRoot 'scripts') 'runtime.py'
    $args = @($PythonLauncher.Args) + @($runtimePy, 'run', $ScriptName) + @($ScriptArgs)
    $res = Invoke-NativeCommand -FilePath $PythonLauncher.LauncherPath -Arguments $args -WorkingDirectory $TargetRoot -TimeoutMs $TimeoutMs
    $parsed = Try-ParseJson -Text $res.Stdout
    return [pscustomobject]@{
        present   = $true
        exit_code = $res.ExitCode
        data      = $parsed
        stderr    = if ([string]::IsNullOrWhiteSpace($res.Stderr)) { $null } else { $res.Stderr.Trim() }
    }
}

function Invoke-VerificationSuite {
    param(
        [Parameter(Mandatory = $true)][object]$PythonLauncher,
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [string]$SmokeUrl = '',
        [bool]$SkillsParityOk = $true
    )
    $hardFailures = New-Object System.Collections.Generic.List[string]
    $warnList = New-Object System.Collections.Generic.List[string]

    $doctor = Invoke-RuntimeDoctor -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot
    if ($null -eq $doctor -or -not $doctor.ready) {
        $hardFailures.Add('runtime doctor reported ready=false')
    }
    if (-not $SkillsParityOk) {
        $hardFailures.Add('skills/ vs .agents/skills/ SKILL.md parity check failed')
    }

    $portRes = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'portability_check.py' -ScriptArgs @('--json')
    $portSummary = $null
    if ($portRes.present) {
        $pErrors = if ($portRes.data) { [int](Get-PropValue -Object $portRes.data -Name 'errors' -Default 0) } else { -1 }
        $pWarns = if ($portRes.data) { [int](Get-PropValue -Object $portRes.data -Name 'warnings' -Default 0) } else { 0 }
        $pChecked = if ($portRes.data) { [int](Get-PropValue -Object $portRes.data -Name 'skills_checked' -Default 0) } else { 0 }
        $portOk = ($portRes.exit_code -eq 0 -and $pErrors -eq 0)
        if (-not $portOk) {
            $hardFailures.Add("portability_check.py failed (exit=$($portRes.exit_code), errors=$pErrors)")
        }
        $portSummary = [pscustomobject]@{
            passed         = $portOk
            exit_code      = $portRes.exit_code
            skills_checked = $pChecked
            errors         = $pErrors
            warnings       = $pWarns
        }
    } else {
        $portSummary = [pscustomobject]@{ passed = $true; skipped = $true; reason = $portRes.error }
    }

    $consRes = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'consistency_check.py' -ScriptArgs @('--json')
    $consSummary = $null
    if ($consRes.present) {
        $cStatus = if ($consRes.data) { [string](Get-PropValue -Object $consRes.data -Name 'status' -Default 'UNKNOWN') } else { 'UNKNOWN' }
        $cErrRaw = if ($consRes.data) { Get-PropValue -Object $consRes.data -Name 'errors' -Default $null } else { $null }
        $cWarnRaw = if ($consRes.data) { Get-PropValue -Object $consRes.data -Name 'warnings' -Default $null } else { $null }
        $cErrors = if ($null -eq $consRes.data) { -1 } elseif ($null -eq $cErrRaw) { 0 } else { (To-StringArray -Items $cErrRaw).Count }
        $cWarns = if ($null -eq $consRes.data -or $null -eq $cWarnRaw) { 0 } else { (To-StringArray -Items $cWarnRaw).Count }
        $consOk = ($consRes.exit_code -eq 0 -and $cStatus -eq 'PASS')
        if (-not $consOk) {
            $hardFailures.Add("consistency_check.py failed (exit=$($consRes.exit_code), status=$cStatus)")
        }
        $consSummary = [pscustomobject]@{
            passed        = $consOk
            exit_code     = $consRes.exit_code
            status        = $cStatus
            errors_count  = $cErrors
            warnings_count = $cWarns
        }
    } else {
        $consSummary = [pscustomobject]@{ passed = $true; skipped = $true; reason = $consRes.error }
    }

    $gAuth = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'google_auth.py' -ScriptArgs @('--check', '--json')
    $gSummary = if ($gAuth.present) {
        $gTierObj = Get-PropValue -Object $gAuth.data -Name 'tier' -Default $null
        [pscustomobject]@{
            exit_code   = $gAuth.exit_code
            tier        = Get-PropValue -Object $gTierObj -Name 'tier' -Default $null
            description = Get-PropValue -Object $gTierObj -Name 'description' -Default $null
            config_dir_in_git_work_tree = Get-PropValue -Object $gAuth.data -Name 'config_dir_in_git_work_tree' -Default $null
        }
    } else {
        [pscustomobject]@{ skipped = $true; reason = $gAuth.error }
    }

    $bAuth = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'backlinks_auth.py' -ScriptArgs @('--check', '--json')
    $bSummary = if ($bAuth.present) {
        $bTierObj = Get-PropValue -Object $bAuth.data -Name 'tier' -Default $null
        [pscustomobject]@{
            exit_code   = $bAuth.exit_code
            status      = Get-PropValue -Object $bAuth.data -Name 'status' -Default $null
            tier        = Get-PropValue -Object $bTierObj -Name 'tier' -Default $null
            description = Get-PropValue -Object $bTierObj -Name 'description' -Default $null
        }
    } else {
        [pscustomobject]@{ skipped = $true; reason = $bAuth.error }
    }

    $mAuth = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'matomo_auth.py' -ScriptArgs @('--check', '--json')
    $mSummary = if ($mAuth.present) {
        $mTierObj = Get-PropValue -Object $mAuth.data -Name 'tier' -Default $null
        $mCredsObj = Get-PropValue -Object $mAuth.data -Name 'credentials' -Default $null
        [pscustomobject]@{
            exit_code   = $mAuth.exit_code
            status      = Get-PropValue -Object $mAuth.data -Name 'status' -Default $null
            tier        = Get-PropValue -Object $mTierObj -Name 'tier' -Default $null
            available   = [bool](Get-PropValue -Object $mCredsObj -Name 'available' -Default $false)
            informational_only = $true
        }
    } else {
        [pscustomobject]@{ skipped = $true; reason = $mAuth.error }
    }

    $sEnv = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'shopify_env.py' -ScriptArgs @('list', '--json')
    $sSummary = if ($sEnv.present) {
        $auths = Get-PropValue -Object $sEnv.data -Name 'authorities' -Default $null
        $authCount = if ($null -ne $auths) { @($auths.PSObject.Properties).Count } else { 0 }
        [pscustomobject]@{
            exit_code          = $sEnv.exit_code
            configured         = ($null -ne (Get-PropValue -Object $sEnv.data -Name 'path' -Default $null))
            authorities_count  = $authCount
            informational_only = $true
        }
    } else {
        [pscustomobject]@{ skipped = $true; reason = $sEnv.error }
    }

    $smokeSummary = $null
    if (-not [string]::IsNullOrWhiteSpace($SmokeUrl)) {
        $fetchRes = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'fetch_page.py' -ScriptArgs @($SmokeUrl, '--json', '--max-text', '200')
        $pageRes = Invoke-RuntimeScriptJson -PythonLauncher $PythonLauncher -TargetRoot $TargetRoot -ScriptName 'page_checks.py' -ScriptArgs @('--url', $SmokeUrl)
        $fetchOk = ($fetchRes.present -and $fetchRes.exit_code -eq 0)
        $pageOk = ($pageRes.present -and $pageRes.exit_code -eq 0)
        if (-not $fetchOk) {
            $hardFailures.Add("smoke test fetch_page.py failed (exit=$($fetchRes.exit_code))")
        }
        if (-not $pageOk) {
            $hardFailures.Add("smoke test page_checks.py failed (exit=$($pageRes.exit_code))")
        }
        $fetchStatusCode = if ($fetchRes.data) { Get-PropValue -Object $fetchRes.data -Name 'status_code' -Default $null } else { $null }
        $pageSummaryObj = if ($pageRes.data) { Get-PropValue -Object $pageRes.data -Name 'summary' -Default $null } else { $null }
        $smokeSummary = [pscustomobject]@{
            url           = $SmokeUrl
            passed        = ($fetchOk -and $pageOk)
            fetch_page    = [pscustomobject]@{ exit_code = $fetchRes.exit_code; status_code = $fetchStatusCode; error = if ($fetchRes.data) { Get-PropValue -Object $fetchRes.data -Name 'error' -Default $null } else { $fetchRes.stderr } }
            page_checks   = [pscustomobject]@{ exit_code = $pageRes.exit_code; summary = $pageSummaryObj; error = if ($pageRes.data) { Get-PropValue -Object $pageRes.data -Name 'error' -Default $null } else { $pageRes.stderr } }
        }
    }

    return [pscustomobject]@{
        Doctor       = $doctor
        HardFailures = [string[]]$hardFailures.ToArray()
        Warnings     = [string[]]$warnList.ToArray()
        Summary      = [pscustomobject]@{
            passed            = ($hardFailures.Count -eq 0)
            hard_failures     = [string[]]$hardFailures.ToArray()
            portability_check = $portSummary
            consistency_check = $consSummary
            google_auth       = $gSummary
            backlinks_auth    = $bSummary
            matomo_auth       = $mSummary
            shopify_env       = $sSummary
            smoke_test        = $smokeSummary
        }
    }
}

function Get-UpdaterRoot {
    $localAppData = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        $localAppData = Join-Path $env:USERPROFILE 'AppData\Local'
    }
    return (Join-Path (Join-Path $localAppData 'claude-seo') 'updater')
}

function Copy-DirectoryExact {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$DestDir
    )
    if (Test-Path -LiteralPath $DestDir) {
        Remove-Item -LiteralPath $DestDir -Recurse -Force
    }
    Copy-Item -LiteralPath $SourceDir -Destination $DestDir -Recurse -Force
}

function Get-DirectoryNames {
    param([Parameter(Mandatory = $true)][string]$ParentDir)
    if (-not (Test-Path -LiteralPath $ParentDir -PathType Container)) {
        return ,@()
    }
    $names = @(Get-ChildItem -LiteralPath $ParentDir -Directory | Select-Object -ExpandProperty Name | Sort-Object)
    return ,([string[]]$names)
}

function Read-UpstreamSkillsManifest {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $manifestPath = Join-Path (Join-Path (Join-Path $RepoDir '.agents') 'skills') '.upstream-skills.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        return [pscustomobject]@{
            Exists = $false
            Path   = $manifestPath
            Skills = @()
        }
    }
    $raw = Try-ParseJson -Text (Read-Utf8File -Path $manifestPath)
    $skills = @()
    if ($raw -is [System.Array]) {
        $skills = To-StringArray -Items $raw
    } elseif ($null -ne $raw) {
        $skills = To-StringArray -Items (Get-PropValue -Object $raw -Name 'skills' -Default @())
    }
    return [pscustomobject]@{
        Exists = $true
        Path   = $manifestPath
        Skills = $skills
    }
}

function Get-ProtectedLocalSkills {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [string[]]$UpstreamKnownSkills = @()
    )
    $upstreamSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($s in @($UpstreamKnownSkills)) {
        [void]$upstreamSet.Add($s)
    }
    $agentsSkillsDir = Join-Path (Join-Path $RepoDir '.agents') 'skills'
    $protected = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath (Join-Path $agentsSkillsDir $script:ProtectedSkillName) -PathType Container) {
        $protected.Add($script:ProtectedSkillName)
    }
    foreach ($dirName in (Get-DirectoryNames -ParentDir $agentsSkillsDir)) {
        if ($dirName -eq $script:ProtectedSkillName) {
            continue
        }
        if (-not $upstreamSet.Contains($dirName)) {
            $protected.Add($dirName)
        }
    }
    return ,([string[]]$protected.ToArray())
}

function Sync-AgentSkills {
    param(
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [string[]]$OldUpstreamSkills = @(),
        [string[]]$ProtectedLocalSkills = @(),
        [string]$UpstreamCommit = '',
        [string]$UpstreamTag = ''
    )
    $upstreamSkillsDir = Join-Path $TargetRoot 'skills'
    $agentsSkillsDir = Join-Path (Join-Path $TargetRoot '.agents') 'skills'
    $manifestPath = Join-Path $agentsSkillsDir '.upstream-skills.json'

    if (-not (Test-Path -LiteralPath $upstreamSkillsDir -PathType Container)) {
        throw "Missing skills/ directory at $upstreamSkillsDir"
    }
    if (-not (Test-Path -LiteralPath $agentsSkillsDir -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $agentsSkillsDir -Force)
    }

    $newUpstreamSkills = Get-DirectoryNames -ParentDir $upstreamSkillsDir
    $newSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $newUpstreamSkills) {
        [void]$newSet.Add($name)
    }

    $protectedSet = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    [void]$protectedSet.Add($script:ProtectedSkillName)
    foreach ($p in @($ProtectedLocalSkills)) {
        [void]$protectedSet.Add($p)
    }

    $removedSkills = New-Object System.Collections.Generic.List[string]
    foreach ($oldName in @($OldUpstreamSkills)) {
        if ($protectedSet.Contains($oldName)) {
            continue
        }
        if (-not $newSet.Contains($oldName)) {
            $obsoleteDir = Join-Path $agentsSkillsDir $oldName
            if (Test-Path -LiteralPath $obsoleteDir -PathType Container) {
                Remove-Item -LiteralPath $obsoleteDir -Recurse -Force
                $removedSkills.Add($oldName)
            }
        }
    }

    $syncedSkills = New-Object System.Collections.Generic.List[string]
    $protectedCollisions = New-Object System.Collections.Generic.List[string]
    foreach ($name in $newUpstreamSkills) {
        if ($protectedSet.Contains($name)) {
            $protectedCollisions.Add($name)
            continue
        }
        $srcDir = Join-Path $upstreamSkillsDir $name
        $dstDir = Join-Path $agentsSkillsDir $name
        Copy-DirectoryExact -SourceDir $srcDir -DestDir $dstDir
        $syncedSkills.Add($name)
    }

    $manifestObj = [ordered]@{
        schema_version  = 1
        updated_at      = [DateTime]::UtcNow.ToString('o')
        upstream_commit = $UpstreamCommit
        upstream_tag    = $UpstreamTag
        skills          = $newUpstreamSkills
    }
    Write-Utf8NoBomFile -Path $manifestPath -Content (($manifestObj | ConvertTo-Json -Depth 6) + "`n")

    $upstreamSkillMdCount = 0
    $agentsSkillMdCount = 0
    foreach ($name in $newUpstreamSkills) {
        if (Test-Path -LiteralPath (Join-Path (Join-Path $upstreamSkillsDir $name) 'SKILL.md') -PathType Leaf) {
            $upstreamSkillMdCount++
        }
        if (-not $protectedSet.Contains($name)) {
            if (Test-Path -LiteralPath (Join-Path (Join-Path $agentsSkillsDir $name) 'SKILL.md') -PathType Leaf) {
                $agentsSkillMdCount++
            }
        }
    }
    $expectedAgentsCount = $upstreamSkillMdCount
    if ($protectedCollisions.Count -gt 0) {
        foreach ($collName in $protectedCollisions) {
            if (Test-Path -LiteralPath (Join-Path (Join-Path $upstreamSkillsDir $collName) 'SKILL.md') -PathType Leaf) {
                $expectedAgentsCount--
            }
        }
    }
    $parityOk = ($agentsSkillMdCount -eq $expectedAgentsCount)
    $selfIntact = Test-Path -LiteralPath (Join-Path (Join-Path $agentsSkillsDir $script:ProtectedSkillName) 'SKILL.md') -PathType Leaf
    if (-not $selfIntact -and (Test-Path -LiteralPath (Join-Path (Join-Path $agentsSkillsDir $script:ProtectedSkillName) 'scripts\update-upstream.ps1') -PathType Leaf)) {
        $selfIntact = $true
    }

    return [pscustomobject]@{
        ParityOk           = ($parityOk -and $selfIntact)
        ProtectedCollision = ($protectedCollisions.Count -gt 0)
        Summary            = [pscustomobject]@{
            manifest_path               = $manifestPath
            manifest_exists             = (Test-Path -LiteralPath $manifestPath -PathType Leaf)
            upstream_skills_count       = $upstreamSkillMdCount
            agents_upstream_skills_count = $agentsSkillMdCount
            skills_parity_ok            = $parityOk
            protected_local_skills      = [string[]]@($protectedSet | Sort-Object)
            synced_skills               = [string[]]$syncedSkills.ToArray()
            removed_skills              = [string[]]$removedSkills.ToArray()
            protected_collisions        = [string[]]$protectedCollisions.ToArray()
        }
    }
}

function Save-PreUpdateBackup {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][object]$HeadInfo,
        [Parameter(Mandatory = $true)][string]$CurrentPluginVer,
        [Parameter(Mandatory = $true)][string]$TargetTagValue,
        [Parameter(Mandatory = $true)][string]$TargetCommitValue,
        [string[]]$OldUpstreamSkills = @(),
        [string[]]$ProtectedLocalSkills = @(),
        [bool]$HadManifest = $false
    )
    $updaterRoot = Get-UpdaterRoot
    $backupsRoot = Join-Path $updaterRoot 'backups'
    if (-not (Test-Path -LiteralPath $backupsRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $backupsRoot -Force)
    }

    $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')
    $baseId = "$stamp-$($HeadInfo.HeadShort)"
    $backupId = $baseId
    $suffix = 2
    while (Test-Path -LiteralPath (Join-Path $backupsRoot $backupId)) {
        $backupId = "$baseId-$suffix"
        $suffix++
    }
    $backupDir = Join-Path $backupsRoot $backupId
    [void](New-Item -ItemType Directory -Path $backupDir -Force)

    $backedUpFiles = New-Object System.Collections.Generic.List[string]
    $backedUpSkills = New-Object System.Collections.Generic.List[string]

    $geminiSrc = Join-Path $RepoDir 'GEMINI.md'
    $hadGemini = Test-Path -LiteralPath $geminiSrc -PathType Leaf
    if ($hadGemini) {
        Copy-Item -LiteralPath $geminiSrc -Destination (Join-Path $backupDir 'GEMINI.md') -Force
        $backedUpFiles.Add('GEMINI.md')
    }

    $promptSrc = Join-Path $RepoDir 'INITIAL_PROMPT.md'
    $hadPrompt = Test-Path -LiteralPath $promptSrc -PathType Leaf
    if ($hadPrompt) {
        Copy-Item -LiteralPath $promptSrc -Destination (Join-Path $backupDir 'INITIAL_PROMPT.md') -Force
        $backedUpFiles.Add('INITIAL_PROMPT.md')
    }

    $agentsSkillsSrc = Join-Path (Join-Path $RepoDir '.agents') 'skills'
    $agentsSkillsBackup = Join-Path (Join-Path $backupDir '.agents') 'skills'
    [void](New-Item -ItemType Directory -Path $agentsSkillsBackup -Force)

    $manifestSrc = Join-Path $agentsSkillsSrc '.upstream-skills.json'
    if ($HadManifest -and (Test-Path -LiteralPath $manifestSrc -PathType Leaf)) {
        Copy-Item -LiteralPath $manifestSrc -Destination (Join-Path $agentsSkillsBackup '.upstream-skills.json') -Force
        $backedUpFiles.Add('.agents/skills/.upstream-skills.json')
    }

    foreach ($skillName in @($ProtectedLocalSkills)) {
        $skillSrc = Join-Path $agentsSkillsSrc $skillName
        if (Test-Path -LiteralPath $skillSrc -PathType Container) {
            Copy-DirectoryExact -SourceDir $skillSrc -DestDir (Join-Path $agentsSkillsBackup $skillName)
            $backedUpSkills.Add($skillName)
        }
    }

    $stateObj = [ordered]@{
        backup_id                    = $backupId
        created_at                   = [DateTime]::UtcNow.ToString('o')
        repo_root                    = $RepoDir
        previous_head                = $HeadInfo.Head
        previous_head_short          = $HeadInfo.HeadShort
        previous_branch              = $HeadInfo.Branch
        previous_plugin_version      = $CurrentPluginVer
        target_tag                   = $TargetTagValue
        target_commit                = $TargetCommitValue
        had_gemini_md                = $hadGemini
        had_initial_prompt_md        = $hadPrompt
        had_upstream_skills_manifest = $HadManifest
        old_upstream_skills          = $OldUpstreamSkills
        protected_local_skills       = [string[]]$backedUpSkills.ToArray()
    }
    Write-Utf8NoBomFile -Path (Join-Path $backupDir 'previous_state.json') -Content (($stateObj | ConvertTo-Json -Depth 8) + "`n")

    $latestPath = Join-Path $updaterRoot 'latest.json'
    $latestObj = [ordered]@{
        backup_id               = $backupId
        backup_dir              = $backupDir
        created_at              = $stateObj.created_at
        repo_root               = $RepoDir
        previous_head           = $HeadInfo.Head
        previous_branch         = $HeadInfo.Branch
        previous_plugin_version = $CurrentPluginVer
        target_tag              = $TargetTagValue
        target_commit           = $TargetCommitValue
    }
    Write-Utf8NoBomFile -Path $latestPath -Content (($latestObj | ConvertTo-Json -Depth 6) + "`n")

    return [pscustomobject]@{
        backup_id               = $backupId
        backup_dir              = $backupDir
        latest_json_path        = $latestPath
        backed_up_files         = [string[]]$backedUpFiles.ToArray()
        backed_up_local_skills  = [string[]]$backedUpSkills.ToArray()
    }
}

function Restore-FromBackup {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][object]$PrevState,
        [switch]$ForceCheckout,
        [switch]$RemoveManifestIfAbsentBefore
    )
    $prevHead = [string](Get-PropValue -Object $PrevState -Name 'previous_head' -Default '')
    $prevBranch = [string](Get-PropValue -Object $PrevState -Name 'previous_branch' -Default 'DETACHED')
    if ([string]::IsNullOrWhiteSpace($prevHead)) {
        throw "Backup state missing previous_head in $BackupDir"
    }

    $restoreRef = $prevHead
    if ($prevBranch -and $prevBranch -ne 'DETACHED') {
        $brRev = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-parse', '--verify', '--quiet', "$prevBranch^{commit}")
        if ($brRev.ExitCode -eq 0 -and $brRev.Stdout.Trim() -eq $prevHead) {
            $restoreRef = $prevBranch
        }
    }

    $checkoutArgs = if ($ForceCheckout) {
        @('checkout', '--quiet', '--force', $restoreRef)
    } else {
        @('checkout', '--quiet', $restoreRef)
    }
    $coRes = Invoke-Git -RepoDir $RepoDir -GitArgs $checkoutArgs
    if ($coRes.ExitCode -ne 0) {
        throw "git checkout $restoreRef failed during rollback: $($coRes.Stderr)"
    }

    $verifyHead = Get-GitHeadInfo -RepoDir $RepoDir
    if ($verifyHead.Head -ne $prevHead) {
        throw "HEAD after rollback ($($verifyHead.Head)) does not match expected $prevHead"
    }

    $curManifest = Read-UpstreamSkillsManifest -RepoDir $RepoDir
    $oldUpstreamRaw = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($curManifest.Skills)) {
        if (-not $oldUpstreamRaw.Contains($item)) { $oldUpstreamRaw.Add($item) }
    }
    foreach ($item in @(To-StringArray -Items (Get-PropValue -Object $PrevState -Name 'old_upstream_skills' -Default @()))) {
        if (-not $oldUpstreamRaw.Contains($item)) { $oldUpstreamRaw.Add($item) }
    }

    if ([bool](Get-PropValue -Object $PrevState -Name 'had_gemini_md' -Default $false)) {
        $gBak = Join-Path $BackupDir 'GEMINI.md'
        if (Test-Path -LiteralPath $gBak -PathType Leaf) {
            Copy-Item -LiteralPath $gBak -Destination (Join-Path $RepoDir 'GEMINI.md') -Force
        }
    }
    if ([bool](Get-PropValue -Object $PrevState -Name 'had_initial_prompt_md' -Default $false)) {
        $pBak = Join-Path $BackupDir 'INITIAL_PROMPT.md'
        if (Test-Path -LiteralPath $pBak -PathType Leaf) {
            Copy-Item -LiteralPath $pBak -Destination (Join-Path $RepoDir 'INITIAL_PROMPT.md') -Force
        }
    }

    $protectedList = To-StringArray -Items (Get-PropValue -Object $PrevState -Name 'protected_local_skills' -Default @())
    $agentsSkillsBackup = Join-Path (Join-Path $BackupDir '.agents') 'skills'
    $agentsSkillsDest = Join-Path (Join-Path $RepoDir '.agents') 'skills'
    if (-not (Test-Path -LiteralPath $agentsSkillsDest -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $agentsSkillsDest -Force)
    }
    foreach ($skillName in $protectedList) {
        $bakSkillDir = Join-Path $agentsSkillsBackup $skillName
        if (Test-Path -LiteralPath $bakSkillDir -PathType Container) {
            Copy-DirectoryExact -SourceDir $bakSkillDir -DestDir (Join-Path $agentsSkillsDest $skillName)
        }
    }

    $prevTag = [string](Get-PropValue -Object $PrevState -Name 'previous_plugin_version' -Default '')
    $syncResult = Sync-AgentSkills `
        -TargetRoot $RepoDir `
        -OldUpstreamSkills ([string[]]$oldUpstreamRaw.ToArray()) `
        -ProtectedLocalSkills $protectedList `
        -UpstreamCommit $prevHead `
        -UpstreamTag $prevTag

    $hadManifest = [bool](Get-PropValue -Object $PrevState -Name 'had_upstream_skills_manifest' -Default $false)
    $manifestDest = Join-Path $agentsSkillsDest '.upstream-skills.json'
    if ($hadManifest) {
        $manifestBak = Join-Path $agentsSkillsBackup '.upstream-skills.json'
        if (Test-Path -LiteralPath $manifestBak -PathType Leaf) {
            Copy-Item -LiteralPath $manifestBak -Destination $manifestDest -Force
        }
    } elseif ($RemoveManifestIfAbsentBefore -and (Test-Path -LiteralPath $manifestDest -PathType Leaf)) {
        Remove-Item -LiteralPath $manifestDest -Force
    }

    return [pscustomobject]@{
        RestoredHead   = $verifyHead.Head
        RestoredBranch = $verifyHead.Branch
        SkillsSync     = $syncResult
    }
}

function New-BaseResult {
    param(
        [Parameter(Mandatory = $true)][string]$ActionName,
        [Parameter(Mandatory = $true)][string]$RepoDir
    )
    return [ordered]@{
        action                        = $ActionName
        status                        = 'ok'
        dry_run                       = [bool]$DryRun
        repo_root                     = $RepoDir
        timestamp_utc                 = [DateTime]::UtcNow.ToString('o')
        current_head                  = $null
        current_head_short            = $null
        current_branch                = $null
        current_plugin_version        = 'unknown'
        target_tag                    = $null
        target_commit                 = $null
        target_commit_short           = $null
        target_plugin_version         = 'unknown'
        commits_ahead_of_head         = 0
        head_commits_not_in_target    = 0
        is_ancestor                   = $false
        update_available              = $false
        fetch_ok                      = $null
        fetch_error                   = $null
        requirements_changed          = $false
        key_files_changed             = @()
        skills_added                  = @()
        skills_removed                = @()
        skills_modified               = @()
        changelog_excerpt             = $null
        dirty_tracked                 = @()
        unknown_untracked             = @()
        untracked_collisions          = @()
        upstream_protected_collisions = @()
        in_repo_shopify_env           = $false
        blocked_reasons               = @()
        warnings                      = @()
        errors                        = @()
        preflight                     = $null
        skills_sync                   = $null
        backup                        = $null
        worktree                      = [ordered]@{
            used    = [bool]$UseWorktree
            path    = $null
            branch  = $null
            created = $false
            merge_commit = $null
        }
        runtime_setup                 = [ordered]@{
            checked             = $false
            doctor_ready_before = $null
            setup_invoked       = $false
            setup_exit_code     = $null
            skip_browser        = [bool]$SkipBrowser
            force_setup         = [bool]$ForceRuntimeSetup
        }
        doctor                        = $null
        verification                  = $null
        planned_actions               = @()
        rolled_back                   = $false
        rollback_error                = $null
        restored_head                 = $null
        restored_branch               = $null
    }
}

function Invoke-FetchUpstream {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $res = Invoke-Git -RepoDir $RepoDir -GitArgs @(
        'fetch', '--no-tags', '--prune', 'upstream',
        '+refs/heads/*:refs/remotes/upstream/*', "+refs/tags/v*:$($script:UpstreamTagPrefix)v*"
    ) -TimeoutMs 120000
    if ($res.ExitCode -eq 0) {
        return [pscustomobject]@{ Ok = $true; Error = $null }
    }
    $errText = ($res.Stderr + "`n" + $res.Stdout).Trim()
    if ([string]::IsNullOrWhiteSpace($errText)) {
        $errText = "Fetch from upstream failed with exit code $($res.ExitCode)"
    }
    return [pscustomobject]@{ Ok = $false; Error = $errText }
}

function Populate-CheckState {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Result,
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][object]$Preflight,
        [switch]$SkipFetch
    )
    $warnings = New-Object System.Collections.Generic.List[string]
    $errors = New-Object System.Collections.Generic.List[string]

    if (-not $Preflight.Summary.python_found) {
        $warnings.Add('No supported base Python (3.11-3.14) found outside .venv.')
    }
    if (@($Preflight.VenvLocks).Count -gt 0) {
        $warnings.Add("Active processes detected holding .venv ($($Preflight.VenvLocks.Count)).")
    }

    $headInfo = Get-GitHeadInfo -RepoDir $RepoDir
    $currVer = Get-CurrentPluginVersion -RepoDir $RepoDir
    $cleanliness = Get-RepoCleanliness -RepoDir $RepoDir

    $Result.current_head = $headInfo.Head
    $Result.current_head_short = $headInfo.HeadShort
    $Result.current_branch = $headInfo.Branch
    $Result.current_plugin_version = $currVer
    $Result.dirty_tracked = $cleanliness.DirtyTracked
    $Result.unknown_untracked = $cleanliness.UnknownUntracked
    $Result.in_repo_shopify_env = $cleanliness.InRepoShopifyEnv

    if ($cleanliness.InRepoShopifyEnv) {
        $warnings.Add('Found .shopify-env inside repository root. Move it to %USERPROFILE%\.config\claude-seo\shopify-env and set $env:SHOPIFY_ENV for isolation.')
    }
    if ($cleanliness.DirtyTracked.Count -gt 0) {
        $warnings.Add("Working tree has $($cleanliness.DirtyTracked.Count) modified/staged tracked file(s); Apply will block until clean.")
    }

    if ($SkipFetch) {
        $Result.fetch_ok = $false
        $Result.fetch_error = 'Skipped fetch due to -DryRun.'
        $warnings.Add('Skipped upstream fetch due to -DryRun; using cached upstream refs.')
    } else {
        Write-LogInfo 'Fetching upstream release tags and branches...'
        $fetchRes = Invoke-FetchUpstream -RepoDir $RepoDir
        $Result.fetch_ok = $fetchRes.Ok
        $Result.fetch_error = $fetchRes.Error
        if (-not $fetchRes.Ok) {
            $warnings.Add("Offline or fetch error: $($fetchRes.Error)")
        }
    }

    $targetInfo = Resolve-TargetRef -RepoDir $RepoDir -RequestedTag $TargetTag
    if (-not $targetInfo.Resolved) {
        $errors.Add($targetInfo.Error)
        $Result.target_tag = $targetInfo.TargetTag
        $Result.warnings = [string[]]$warnings.ToArray()
        $Result.errors = [string[]]$errors.ToArray()
        return [pscustomobject]@{ Ok = $false; TargetInfo = $targetInfo }
    }

    $Result.target_tag = $targetInfo.TargetTag
    $Result.target_commit = $targetInfo.Commit
    $Result.target_commit_short = $targetInfo.CommitShort
    $Result.target_plugin_version = Get-TargetPluginVersion -RepoDir $RepoDir -CommitSha $targetInfo.Commit

    $aheadRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-list', '--count', "$($headInfo.Head)..$($targetInfo.Commit)")
    $behindRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('rev-list', '--count', "$($targetInfo.Commit)..$($headInfo.Head)")
    $ancRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('merge-base', '--is-ancestor', $headInfo.Head, $targetInfo.Commit)

    $aheadCount = if ($aheadRes.ExitCode -eq 0) { [int]$aheadRes.Stdout.Trim() } else { 0 }
    $behindCount = if ($behindRes.ExitCode -eq 0) { [int]$behindRes.Stdout.Trim() } else { 0 }
    $isAnc = ($ancRes.ExitCode -eq 0)

    $Result.commits_ahead_of_head = $aheadCount
    $Result.head_commits_not_in_target = $behindCount
    $Result.is_ancestor = $isAnc
    $Result.update_available = (($headInfo.Head -ne $targetInfo.Commit) -and ($aheadCount -gt 0))

    $diffSummary = Get-TargetDiffSummary -RepoDir $RepoDir -FromCommit $headInfo.Head -ToCommit $targetInfo.Commit
    $Result.requirements_changed = $diffSummary.RequirementsChanged
    $Result.key_files_changed = $diffSummary.KeyFilesChanged

    $skillDelta = Get-SkillDelta -RepoDir $RepoDir -FromCommit $headInfo.Head -ToCommit $targetInfo.Commit
    $Result.skills_added = $skillDelta.Added
    $Result.skills_removed = $skillDelta.Removed
    $Result.skills_modified = $skillDelta.Modified

    $Result.changelog_excerpt = Get-ChangelogExcerpt `
        -RepoDir $RepoDir `
        -TargetCommit $targetInfo.Commit `
        -CurrentPluginVer $currVer `
        -TargetPluginVer $Result.target_plugin_version

    $collisions = Get-TargetCollisions -RepoDir $RepoDir -TargetCommit $targetInfo.Commit -UnknownUntracked $cleanliness.UnknownUntracked
    $Result.untracked_collisions = $collisions.UntrackedCollisions
    $Result.upstream_protected_collisions = $collisions.UpstreamProtectedCollisions

    if ($collisions.UntrackedCollisions.Count -gt 0) {
        $warnings.Add("Untracked file collision(s) with target tree: $($collisions.UntrackedCollisions -join ', ')")
    }
    if ($collisions.UpstreamProtectedCollisions.Count -gt 0) {
        $warnings.Add("Upstream target contains protected local path(s): $($collisions.UpstreamProtectedCollisions -join ', ')")
    }

    $Result.warnings = [string[]]$warnings.ToArray()
    $Result.errors = [string[]]$errors.ToArray()

    return [pscustomobject]@{
        Ok         = $true
        TargetInfo = $targetInfo
        HeadInfo   = $headInfo
        Cleanliness = $cleanliness
    }
}

function Resolve-TargetWorktreePath {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][string]$TagOrRef
    )
    $safe = ($TagOrRef -replace '[^A-Za-z0-9._-]', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($safe)) {
        $safe = 'target'
    }
    $rawPath = if ([string]::IsNullOrWhiteSpace($WorktreePath)) {
        Join-Path (Split-Path -Path $RepoDir -Parent) "claude-seo-$safe"
    } else {
        $WorktreePath
    }
    $resolved = if ([System.IO.Path]::IsPathRooted($rawPath)) {
        [System.IO.Path]::GetFullPath($rawPath)
    } else {
        [System.IO.Path]::GetFullPath((Join-Path $RepoDir $rawPath))
    }
    return [pscustomobject]@{
        SafeTag = $safe
        Branch  = "antigravity-$safe"
        Path    = $resolved
    }
}

function Invoke-CheckAction {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][object]$Preflight
    )
    $result = New-BaseResult -ActionName 'Check' -RepoDir $RepoDir
    $result.preflight = $Preflight.Summary
    if ($null -ne $Preflight.PythonLauncher) {
        $result.doctor = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
    }

    $state = Populate-CheckState -Result $result -RepoDir $RepoDir -Preflight $Preflight -SkipFetch:$DryRun
    if (-not $state.Ok) {
        $result.status = 'error'
        return @{ Result = $result; ExitCode = 1 }
    }

    $manifest = Read-UpstreamSkillsManifest -RepoDir $RepoDir
    $oldSkills = if ($manifest.Exists) { $manifest.Skills } else { Get-DirectoryNames -ParentDir (Join-Path $RepoDir 'skills') }
    $protected = Get-ProtectedLocalSkills -RepoDir $RepoDir -UpstreamKnownSkills $oldSkills
    $result.skills_sync = [ordered]@{
        manifest_path          = $manifest.Path
        manifest_exists        = $manifest.Exists
        protected_local_skills = $protected
    }

    if ($DryRun) {
        $result.status = 'dry-run'
        $result.planned_actions = @('Inspect cached upstream refs and working tree state (fetch skipped by -DryRun).')
    } elseif (-not $result.fetch_ok) {
        $result.status = 'offline'
    } else {
        $result.status = 'ok'
    }

    return @{ Result = $result; ExitCode = 0 }
}

function Invoke-ApplyAction {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][object]$Preflight
    )
    $result = New-BaseResult -ActionName 'Apply' -RepoDir $RepoDir
    $result.preflight = $Preflight.Summary

    if ($UseWorktree) {
        $wtPreview = Resolve-TargetWorktreePath -RepoDir $RepoDir -TagOrRef $(if ($TargetTag) { $TargetTag } else { 'latest' })
        $result.worktree.path = $wtPreview.Path
        $result.worktree.branch = $wtPreview.Branch
    }

    $state = Populate-CheckState -Result $result -RepoDir $RepoDir -Preflight $Preflight -SkipFetch:$DryRun
    if (-not $state.Ok) {
        $result.status = 'error'
        return @{ Result = $result; ExitCode = 1 }
    }

    $blocked = New-Object System.Collections.Generic.List[string]
    if (-not $Preflight.Summary.python_found) {
        $blocked.Add('No supported base Python (3.11-3.14) found outside .venv.')
    }
    if (@($Preflight.VenvLocks).Count -gt 0) {
        $blocked.Add('Running process holds handle under .venv; close it before Apply.')
    }
    if ($result.dirty_tracked.Count -gt 0) {
        $blocked.Add("Dirty tracked upstream files present: $($result.dirty_tracked -join '; ')")
    }
    if ($result.untracked_collisions.Count -gt 0) {
        $blocked.Add("Untracked file collision(s) with target: $($result.untracked_collisions -join ', ')")
    }
    if ($result.upstream_protected_collisions.Count -gt 0) {
        $blocked.Add("Target tree tracks protected Antigravity path(s): $($result.upstream_protected_collisions -join ', ')")
    }
    if (-not $UseWorktree -and $result.current_branch -ne 'DETACHED' -and -not $result.is_ancestor) {
        $blocked.Add("Local branch '$($result.current_branch)' has commits not reachable from $($result.target_tag); use -UseWorktree or resolve branch first.")
    }
    if (-not $DryRun -and -not $result.fetch_ok -and [string]::IsNullOrWhiteSpace($TargetTag)) {
        $blocked.Add("Failed to fetch upstream refs while no explicit -TargetTag was specified: $($result.fetch_error)")
    }
    if ($ExpectedCommit -and $result.target_commit -ne $ExpectedCommit) {
        $blocked.Add("Upstream target changed since review: expected $ExpectedCommit, found $($result.target_commit). Run Check again.")
    }

    if ($Merge -and (-not $UseWorktree -or $result.current_branch -eq 'DETACHED')) {
        $blocked.Add('-Merge requires -UseWorktree and a checked-out local branch.')
    }

    if ($Merge -and $blocked.Count -eq 0 -and -not $result.update_available) {
        $result.status = 'up-to-date'
        return @{ Result = $result; ExitCode = 0 }
    }

    if ($UseWorktree) {
        $wtInfo = Resolve-TargetWorktreePath -RepoDir $RepoDir -TagOrRef $result.target_tag
        $result.worktree.path = $wtInfo.Path
        $result.worktree.branch = $wtInfo.Branch
        if (Test-Path -LiteralPath $wtInfo.Path) {
            $blocked.Add("Target worktree path already exists: $($wtInfo.Path)")
        }
        $brCheck = Invoke-Git -RepoDir $RepoDir -GitArgs @('show-ref', '--verify', '--quiet', "refs/heads/$($wtInfo.Branch)")
        if ($brCheck.ExitCode -eq 0) {
            $blocked.Add("Git branch '$($wtInfo.Branch)' already exists.")
        }
        $wtVenvLocks = Get-VenvLockProcesses -VenvDirs @((Join-Path $wtInfo.Path '.venv'))
        if (@($wtVenvLocks).Count -gt 0) {
            $blocked.Add("Running process holds handle under target worktree .venv.")
        }
    }

    $manifest = Read-UpstreamSkillsManifest -RepoDir $RepoDir
    $oldUpstreamSkills = if ($manifest.Exists) {
        $manifest.Skills
    } else {
        $fromDisk = Get-DirectoryNames -ParentDir (Join-Path $RepoDir 'skills')
        if ($fromDisk.Count -gt 0) { $fromDisk } else { @((Get-SkillTreeMap -RepoDir $RepoDir -CommitSha $result.current_head).Keys | Sort-Object) }
    }
    $protectedLocalSkills = Get-ProtectedLocalSkills -RepoDir $RepoDir -UpstreamKnownSkills $oldUpstreamSkills

    if ($blocked.Count -gt 0) {
        $result.status = 'blocked'
        $result.blocked_reasons = [string[]]$blocked.ToArray()
        $result.errors = [string[]]$blocked.ToArray()
        return @{ Result = $result; ExitCode = 1 }
    }

    if ($null -ne $Preflight.PythonLauncher) {
        $result.doctor = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
        $result.runtime_setup.checked = $true
        $result.runtime_setup.doctor_ready_before = $result.doctor.ready
    }

    if ($DryRun) {
        $planned = New-Object System.Collections.Generic.List[string]
        if ($UseWorktree) {
            $worktreeBase = if ($Merge) { $result.current_head_short } else { $result.target_commit_short }
            $planned.Add("Create isolated git worktree at '$($result.worktree.path)' on branch '$($result.worktree.branch)' from $worktreeBase.")
            if ($Merge) {
                $planned.Add("Merge $($result.target_tag) into the worktree and commit the synced skills after verification.")
            }
            $planned.Add("Copy GEMINI.md, INITIAL_PROMPT.md, and protected local skills ($($protectedLocalSkills -join ', ')) into worktree.")
            $planned.Add("Sync skills/ -> .agents/skills/ and write .upstream-skills.json inside worktree.")
            $planned.Add("Run runtime.py setup$(if ($SkipBrowser) { ' --skip-browser' }) inside worktree.")
            $planned.Add("Run verification suite inside worktree without mutating current workspace.")
        } else {
            $planned.Add("Save pre-update backup and state pointer under %LOCALAPPDATA%\claude-seo\updater\.")
            if ($result.current_head -ne $result.target_commit) {
                $planned.Add("Run git checkout --quiet $($state.TargetInfo.CheckoutRef) ($($result.target_commit_short)).")
            } else {
                $planned.Add("HEAD already at $($result.target_commit_short); skip git checkout.")
            }
            $planned.Add("Sync skills/ -> .agents/skills/ and update .upstream-skills.json while protecting: $($protectedLocalSkills -join ', ').")
            $needsSetup = ($ForceRuntimeSetup -or $result.requirements_changed -or ($null -ne $result.doctor -and -not $result.doctor.ready))
            if ($needsSetup) {
                $planned.Add("Run runtime.py doctor --json and invoke runtime.py setup$(if ($SkipBrowser) { ' --skip-browser' }).")
            } else {
                $planned.Add("Run runtime.py doctor --json (skip setup if ready=true).")
            }
            $planned.Add("Run post-update verification checks (doctor, portability_check, consistency_check, auth checks, shopify_env$(if ($SmokeTestUrl) { ", smoke test $SmokeTestUrl" })).")
        }
        $result.status = 'dry-run'
        $result.planned_actions = [string[]]$planned.ToArray()
        $result.skills_sync = [ordered]@{
            manifest_path          = $manifest.Path
            manifest_exists        = $manifest.Exists
            protected_local_skills = $protectedLocalSkills
        }
        return @{ Result = $result; ExitCode = 0 }
    }

    if ($UseWorktree) {
        $wtInfo = Resolve-TargetWorktreePath -RepoDir $RepoDir -TagOrRef $result.target_tag
        Write-LogInfo "Creating isolated worktree at $($wtInfo.Path)..."
        $worktreeBase = if ($Merge) { $result.current_head } else { $state.TargetInfo.CheckoutRef }
        $wtRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('worktree', 'add', '-b', $wtInfo.Branch, $wtInfo.Path, $worktreeBase)
        if ($wtRes.ExitCode -ne 0) {
            $result.status = 'failed'
            $result.errors = @("git worktree add failed: $($wtRes.Stderr.Trim())")
            return @{ Result = $result; ExitCode = 1 }
        }
        $result.worktree.created = $true

        if ($Merge) {
            $mergeRes = Invoke-Git -RepoDir $wtInfo.Path -GitArgs @('merge', '--no-ff', '--no-commit', $result.target_commit)
            if ($mergeRes.ExitCode -ne 0) {
                $result.status = 'failed'
                $result.errors = @("Merge failed in '$($wtInfo.Path)': $($mergeRes.Stdout) $($mergeRes.Stderr)")
                return @{ Result = $result; ExitCode = 1 }
            }
        }

        foreach ($localFile in $script:AllowedUntrackedExact) {
            $srcFile = Join-Path $RepoDir $localFile
            if (Test-Path -LiteralPath $srcFile -PathType Leaf) {
                Copy-Item -LiteralPath $srcFile -Destination (Join-Path $wtInfo.Path $localFile) -Force
            }
        }
        $wtAgentsSkills = Join-Path (Join-Path $wtInfo.Path '.agents') 'skills'
        if (-not (Test-Path -LiteralPath $wtAgentsSkills -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $wtAgentsSkills -Force)
        }
        foreach ($pSkill in $protectedLocalSkills) {
            $srcSkill = Join-Path (Join-Path (Join-Path $RepoDir '.agents') 'skills') $pSkill
            if (Test-Path -LiteralPath $srcSkill -PathType Container) {
                Copy-DirectoryExact -SourceDir $srcSkill -DestDir (Join-Path $wtAgentsSkills $pSkill)
            }
        }

        $syncRes = Sync-AgentSkills `
            -TargetRoot $wtInfo.Path `
            -OldUpstreamSkills $oldUpstreamSkills `
            -ProtectedLocalSkills $protectedLocalSkills `
            -UpstreamCommit $result.target_commit `
            -UpstreamTag $result.target_tag
        $result.skills_sync = $syncRes.Summary
        if ($Merge -and $syncRes.ProtectedCollision) {
            $result.status = 'failed'
            $result.errors = @("Upstream skills conflict with protected local skills: $($syncRes.Summary.protected_collisions -join ', ')")
            return @{ Result = $result; ExitCode = 1 }
        }

        $wtDoctorBefore = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $wtInfo.Path
        $result.runtime_setup.checked = $true
        $result.runtime_setup.doctor_ready_before = $wtDoctorBefore.ready

        if (-not $wtDoctorBefore.ready -or $ForceRuntimeSetup) {
            $setupRes = Invoke-RuntimeSetup -PythonLauncher $Preflight.PythonLauncher -TargetRoot $wtInfo.Path -SkipBrowserFlag:$SkipBrowser
            $result.runtime_setup.setup_invoked = $true
            $result.runtime_setup.setup_exit_code = $setupRes.ExitCode
            if ($setupRes.ExitCode -eq 10) {
                $result.warnings = @($result.warnings) + @('runtime.py setup completed core environment, but Chromium browser install was incomplete (exit 10).')
            } elseif ($setupRes.ExitCode -ne 0) {
                $result.status = 'failed'
                $result.errors = @("runtime.py setup failed in worktree (exit $($setupRes.ExitCode)): $($setupRes.Stderr.Trim())")
                return @{ Result = $result; ExitCode = 1 }
            }
        }

        $verif = Invoke-VerificationSuite `
            -PythonLauncher $Preflight.PythonLauncher `
            -TargetRoot $wtInfo.Path `
            -SmokeUrl $SmokeTestUrl `
            -SkillsParityOk $syncRes.ParityOk
        $result.doctor = $verif.Doctor
        $result.verification = $verif.Summary
        if (-not $verif.Summary.passed) {
            $result.status = 'failed'
            $result.errors = $verif.HardFailures
            return @{ Result = $result; ExitCode = 1 }
        }
        if ($Merge) {
            $mirrorPaths = @('.agents/skills/.upstream-skills.json') + @(
                $syncRes.Summary.synced_skills | ForEach-Object { ".agents/skills/$_" }
            )
            $addRes = Invoke-Git -RepoDir $wtInfo.Path -GitArgs (@('add', '-f', '--') + $mirrorPaths)
            if ($addRes.ExitCode -ne 0) {
                throw "Could not stage synchronized skills: $($addRes.Stderr)"
            }
            foreach ($name in $syncRes.Summary.removed_skills) {
                $removeRes = Invoke-Git -RepoDir $wtInfo.Path -GitArgs @('rm', '-r', '--ignore-unmatch', '--', ".agents/skills/$name")
                if ($removeRes.ExitCode -ne 0) {
                    throw "Could not stage removal of mirrored skill '$name': $($removeRes.Stderr)"
                }
            }
            $commitRes = Invoke-Git -RepoDir $wtInfo.Path -GitArgs @('commit', '-m', "chore(upstream): merge $($result.target_tag)")
            if ($commitRes.ExitCode -ne 0) {
                throw "Could not commit the verified upstream merge: $($commitRes.Stderr)"
            }
            $result.worktree.merge_commit = (Get-GitHeadInfo -RepoDir $wtInfo.Path).Head
        }
        $result.status = 'ok'
        return @{ Result = $result; ExitCode = 0 }
    }

    Write-LogInfo 'Saving pre-update backup...'
    $backupInfo = Save-PreUpdateBackup `
        -RepoDir $RepoDir `
        -HeadInfo $state.HeadInfo `
        -CurrentPluginVer $result.current_plugin_version `
        -TargetTagValue $result.target_tag `
        -TargetCommitValue $result.target_commit `
        -OldUpstreamSkills $oldUpstreamSkills `
        -ProtectedLocalSkills $protectedLocalSkills `
        -HadManifest $manifest.Exists
    $result.backup = $backupInfo

    $prevStateObj = Try-ParseJson -Text (Read-Utf8File -Path (Join-Path $backupInfo.backup_dir 'previous_state.json'))

    try {
        if ($result.current_head -ne $result.target_commit) {
            Write-LogInfo "Checking out $($state.TargetInfo.CheckoutRef)..."
            $coRes = Invoke-Git -RepoDir $RepoDir -GitArgs @('checkout', '--quiet', $state.TargetInfo.CheckoutRef)
            if ($coRes.ExitCode -ne 0) {
                throw "git checkout $($state.TargetInfo.CheckoutRef) failed: $($coRes.Stderr.Trim())"
            }
        }

        Write-LogInfo 'Syncing .agents/skills/ (protecting local skills)...'
        $syncRes = Sync-AgentSkills `
            -TargetRoot $RepoDir `
            -OldUpstreamSkills $oldUpstreamSkills `
            -ProtectedLocalSkills $protectedLocalSkills `
            -UpstreamCommit $result.target_commit `
            -UpstreamTag $result.target_tag
        $result.skills_sync = $syncRes.Summary
        if (-not $syncRes.ParityOk) {
            throw 'skills/ vs .agents/skills/ parity verification failed after sync.'
        }

        $docBeforeSetup = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
        $result.runtime_setup.checked = $true
        $result.runtime_setup.doctor_ready_before = $docBeforeSetup.ready

        if (-not $docBeforeSetup.ready -or $ForceRuntimeSetup) {
            $setupRes = Invoke-RuntimeSetup -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir -SkipBrowserFlag:$SkipBrowser
            $result.runtime_setup.setup_invoked = $true
            $result.runtime_setup.setup_exit_code = $setupRes.ExitCode
            if ($setupRes.ExitCode -eq 10) {
                $result.warnings = @($result.warnings) + @('runtime.py setup completed core environment, but Chromium browser install was incomplete (exit 10).')
            } elseif ($setupRes.ExitCode -ne 0) {
                throw "runtime.py setup failed with exit code $($setupRes.ExitCode): $($setupRes.Stderr.Trim())"
            }
        }

        $docAfterSetup = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
        $result.doctor = $docAfterSetup
        if ($null -eq $docAfterSetup -or -not $docAfterSetup.ready) {
            throw "runtime.py doctor reported ready=false after update: $($docAfterSetup.reasons -join '; ')"
        }
    } catch {
        $applyErr = $_.Exception.Message
        Write-LogWarn "In-place Apply failed ($applyErr); starting auto-rollback..."
        try {
            $rb = Restore-FromBackup `
                -RepoDir $RepoDir `
                -BackupDir $backupInfo.backup_dir `
                -PrevState $prevStateObj `
                -ForceCheckout `
                -RemoveManifestIfAbsentBefore
            $rbDoctor = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
            if ($null -ne $rbDoctor -and -not $rbDoctor.ready) {
                [void](Invoke-RuntimeSetup -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir -SkipBrowserFlag:$SkipBrowser)
                $rbDoctor = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
            }
            $result.doctor = $rbDoctor
            $result.rolled_back = $true
            $result.restored_head = $rb.RestoredHead
            $result.restored_branch = $rb.RestoredBranch
            $result.skills_sync = $rb.SkillsSync.Summary
        } catch {
            $result.rolled_back = $false
            $result.rollback_error = $_.Exception.Message
        }
        $result.status = 'failed'
        $result.errors = @($applyErr)
        return @{ Result = $result; ExitCode = 1 }
    }

    Write-LogInfo 'Running post-update verification checks...'
    $verif = Invoke-VerificationSuite `
        -PythonLauncher $Preflight.PythonLauncher `
        -TargetRoot $RepoDir `
        -SmokeUrl $SmokeTestUrl `
        -SkillsParityOk $true
    $result.doctor = $verif.Doctor
    $result.verification = $verif.Summary
    if (-not $verif.Summary.passed) {
        $result.status = 'failed'
        $result.errors = $verif.HardFailures
        return @{ Result = $result; ExitCode = 1 }
    }

    $result.status = 'ok'
    return @{ Result = $result; ExitCode = 0 }
}

function Resolve-BackupTarget {
    $updaterRoot = Get-UpdaterRoot
    $backupsRoot = Join-Path $updaterRoot 'backups'
    $latestPath = Join-Path $updaterRoot 'latest.json'

    $selectedId = $BackupId.Trim()
    $selectedDir = $null
    if (-not [string]::IsNullOrWhiteSpace($selectedId)) {
        if ($selectedId -notmatch '^[A-Za-z0-9._-]+$') {
            return [pscustomobject]@{ Found = $false; Error = "Invalid BackupId format: '$selectedId'" }
        }
        $selectedDir = Join-Path $backupsRoot $selectedId
    } else {
        if (-not (Test-Path -LiteralPath $latestPath -PathType Leaf)) {
            return [pscustomobject]@{ Found = $false; Error = "No latest.json backup pointer found at $latestPath" }
        }
        $latestObj = Try-ParseJson -Text (Read-Utf8File -Path $latestPath)
        $selectedId = [string](Get-PropValue -Object $latestObj -Name 'backup_id' -Default '')
        $selectedDir = [string](Get-PropValue -Object $latestObj -Name 'backup_dir' -Default '')
        if ([string]::IsNullOrWhiteSpace($selectedDir) -and -not [string]::IsNullOrWhiteSpace($selectedId)) {
            $selectedDir = Join-Path $backupsRoot $selectedId
        }
    }

    if ([string]::IsNullOrWhiteSpace($selectedDir) -or -not (Test-Path -LiteralPath $selectedDir -PathType Container)) {
        return [pscustomobject]@{ Found = $false; Error = "Backup directory not found: $selectedDir" }
    }
    $stateFile = Join-Path $selectedDir 'previous_state.json'
    if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) {
        return [pscustomobject]@{ Found = $false; Error = "Backup state file missing: $stateFile" }
    }
    $stateObj = Try-ParseJson -Text (Read-Utf8File -Path $stateFile)
    if ($null -eq $stateObj) {
        return [pscustomobject]@{ Found = $false; Error = "Backup state file is invalid JSON: $stateFile" }
    }

    return [pscustomobject]@{
        Found      = $true
        BackupId   = $selectedId
        BackupDir  = $selectedDir
        LatestPath = $latestPath
        State      = $stateObj
    }
}

function Invoke-RollbackAction {
    param(
        [Parameter(Mandatory = $true)][string]$RepoDir,
        [Parameter(Mandatory = $true)][object]$Preflight
    )
    $result = New-BaseResult -ActionName 'Rollback' -RepoDir $RepoDir
    $result.preflight = $Preflight.Summary

    $headInfo = Get-GitHeadInfo -RepoDir $RepoDir
    $currVer = Get-CurrentPluginVersion -RepoDir $RepoDir
    $cleanliness = Get-RepoCleanliness -RepoDir $RepoDir
    $result.current_head = $headInfo.Head
    $result.current_head_short = $headInfo.HeadShort
    $result.current_branch = $headInfo.Branch
    $result.current_plugin_version = $currVer
    $result.dirty_tracked = $cleanliness.DirtyTracked
    $result.unknown_untracked = $cleanliness.UnknownUntracked
    $result.in_repo_shopify_env = $cleanliness.InRepoShopifyEnv

    $bak = Resolve-BackupTarget
    if (-not $bak.Found) {
        $result.status = 'error'
        $result.errors = @($bak.Error)
        return @{ Result = $result; ExitCode = 1 }
    }

    $prevHead = [string](Get-PropValue -Object $bak.State -Name 'previous_head' -Default '')
    $prevBranch = [string](Get-PropValue -Object $bak.State -Name 'previous_branch' -Default 'DETACHED')
    $prevVer = [string](Get-PropValue -Object $bak.State -Name 'previous_plugin_version' -Default 'unknown')
    $result.backup = [ordered]@{
        backup_id              = $bak.BackupId
        backup_dir             = $bak.BackupDir
        latest_json_path       = $bak.LatestPath
        previous_head          = $prevHead
        previous_branch        = $prevBranch
        previous_plugin_version = $prevVer
    }
    $result.target_commit = $prevHead
    $result.target_plugin_version = $prevVer

    $blocked = New-Object System.Collections.Generic.List[string]
    if (-not $Preflight.Summary.python_found) {
        $blocked.Add('No supported base Python (3.11-3.14) found outside .venv.')
    }
    if (@($Preflight.VenvLocks).Count -gt 0) {
        $blocked.Add('Running process holds handle under .venv; close it before Rollback.')
    }
    if ($cleanliness.DirtyTracked.Count -gt 0) {
        $blocked.Add("Dirty tracked upstream files present: $($cleanliness.DirtyTracked -join '; ')")
    }
    if ($blocked.Count -gt 0) {
        $result.status = 'blocked'
        $result.blocked_reasons = [string[]]$blocked.ToArray()
        $result.errors = [string[]]$blocked.ToArray()
        return @{ Result = $result; ExitCode = 1 }
    }

    if ($DryRun) {
        $result.status = 'dry-run'
        $result.planned_actions = @(
            "Restore git ref to $prevBranch ($prevHead) from backup $($bak.BackupId).",
            'Restore backed-up GEMINI.md, INITIAL_PROMPT.md, and protected custom skills.',
            'Sync .agents/skills/ to restored skills/ directory.',
            'Run runtime.py doctor --json and invoke setup only if ready=false.',
            'Run post-rollback verification checks.'
        )
        return @{ Result = $result; ExitCode = 0 }
    }

    try {
        Write-LogInfo "Rolling back to backup $($bak.BackupId) ($prevHead)..."
        $rb = Restore-FromBackup -RepoDir $RepoDir -BackupDir $bak.BackupDir -PrevState $bak.State
        $result.restored_head = $rb.RestoredHead
        $result.restored_branch = $rb.RestoredBranch
        $result.skills_sync = $rb.SkillsSync.Summary
        $result.rolled_back = $true

        $docBeforeSetup = Invoke-RuntimeDoctor -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir
        $result.runtime_setup.checked = $true
        $result.runtime_setup.doctor_ready_before = $docBeforeSetup.ready

        if (-not $docBeforeSetup.ready -or $ForceRuntimeSetup) {
            $setupRes = Invoke-RuntimeSetup -PythonLauncher $Preflight.PythonLauncher -TargetRoot $RepoDir -SkipBrowserFlag:$SkipBrowser
            $result.runtime_setup.setup_invoked = $true
            $result.runtime_setup.setup_exit_code = $setupRes.ExitCode
            if ($setupRes.ExitCode -eq 10) {
                $result.warnings = @($result.warnings) + @('runtime.py setup completed core environment, but Chromium browser install was incomplete (exit 10).')
            } elseif ($setupRes.ExitCode -ne 0) {
                throw "runtime.py setup failed during rollback (exit $($setupRes.ExitCode)): $($setupRes.Stderr.Trim())"
            }
        }

        $verif = Invoke-VerificationSuite `
            -PythonLauncher $Preflight.PythonLauncher `
            -TargetRoot $RepoDir `
            -SmokeUrl $SmokeTestUrl `
            -SkillsParityOk $rb.SkillsSync.ParityOk
        $result.doctor = $verif.Doctor
        $result.verification = $verif.Summary
        if (-not $verif.Summary.passed) {
            $result.status = 'failed'
            $result.errors = $verif.HardFailures
            return @{ Result = $result; ExitCode = 1 }
        }

        $result.status = 'ok'
        return @{ Result = $result; ExitCode = 0 }
    } catch {
        $result.status = 'failed'
        $result.rollback_error = $_.Exception.Message
        $result.errors = @($_.Exception.Message)
        return @{ Result = $result; ExitCode = 1 }
    }
}

function Emit-OutputAndExit {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Payload,
        [Parameter(Mandatory = $true)][int]$ExitCode
    )
    if ($Json) {
        try {
            [Console]::OutputEncoding = $script:Utf8NoBom
        } catch {
        }
        Write-Output (ConvertTo-AsciiJson -InputObject $Payload)
    } else {
        Write-Host "Action: $($Payload.action) | Status: $($Payload.status)"
        if ($Payload.current_head_short) {
            Write-Host "Current: $($Payload.current_plugin_version) ($($Payload.current_head_short), $($Payload.current_branch))"
        }
        if ($Payload.target_tag) {
            Write-Host "Target:  $($Payload.target_tag) ($($Payload.target_commit_short), version $($Payload.target_plugin_version), commits ahead=$($Payload.commits_ahead_of_head), update_available=$($Payload.update_available))"
        }
        if (@($Payload.warnings).Count -gt 0) {
            foreach ($w in @($Payload.warnings)) {
                Write-Host "[WARN] $w" -ForegroundColor Yellow
            }
        }
        if (@($Payload.blocked_reasons).Count -gt 0) {
            foreach ($b in @($Payload.blocked_reasons)) {
                Write-Host "[BLOCKED] $b" -ForegroundColor Red
            }
        }
        if (@($Payload.errors).Count -gt 0) {
            foreach ($e in @($Payload.errors)) {
                Write-Host "[ERROR] $e" -ForegroundColor Red
            }
        }
        if ($Payload.rolled_back) {
            Write-Host "Rolled back to $($Payload.restored_branch) ($($Payload.restored_head))."
        }
    }
    exit $ExitCode
}

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') '..') '..'))

try {
    $preflight = Invoke-Preflight -RepoDir $repoRoot
    if (-not $preflight.RepoValid -or -not $preflight.GitAvailable) {
        $failPayload = New-BaseResult -ActionName $Action -RepoDir $repoRoot
        $failPayload.status = 'error'
        $failPayload.preflight = $preflight.Summary
        $errMsgs = New-Object System.Collections.Generic.List[string]
        if (-not $preflight.RepoValid) {
            $errMsgs.Add("Invalid repository root '$repoRoot'; missing: $($preflight.MissingRepo -join ', ')")
        }
        if (-not $preflight.GitAvailable) {
            $errMsgs.Add('git executable is not available in PATH.')
        }
        $failPayload.errors = [string[]]$errMsgs.ToArray()
        Emit-OutputAndExit -Payload $failPayload -ExitCode 1
    }

    $outcome = switch ($Action) {
        'Check'    { Invoke-CheckAction -RepoDir $repoRoot -Preflight $preflight }
        'Apply'    { Invoke-ApplyAction -RepoDir $repoRoot -Preflight $preflight }
        'Rollback' { Invoke-RollbackAction -RepoDir $repoRoot -Preflight $preflight }
    }
    Emit-OutputAndExit -Payload $outcome.Result -ExitCode $outcome.ExitCode
} catch {
    $errPayload = New-BaseResult -ActionName $Action -RepoDir $repoRoot
    $errPayload.status = 'error'
    $errPayload.errors = @($_.Exception.Message)
    Emit-OutputAndExit -Payload $errPayload -ExitCode 1
}
