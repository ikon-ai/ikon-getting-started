# IKON tool installer for Windows
#
#   irm https://ikonai.com/install.ps1 | iex
#   & ([scriptblock]::Create((irm https://ikonai.com/install.ps1))) --machine
#   powershell -ExecutionPolicy Bypass -File install-ikon.ps1 [options]
#
# Checks the .NET SDK, Node.js, Git and the IKON tool, installs whatever is missing or too old,
# signs you in and reinstalls the IKON tool packages. Run it again to repair an install, or to
# update the .NET SDK and Node.js that it put in your own folders.
#
# It also puts the installed programs on your PATH, adds the IKON plugin to your coding agents and, when you run it
# at a terminal, trusts a certificate for HTTPS on this computer. The first screen lists these changes.
#
# Options:
#   --machine      Install for every user with winget, which needs an administrator.
#                  Without it everything goes into your own folders and no administrator is needed.
#   --format json  One JSON event per line on stdout, everything else on stderr. Never prompts
#                  and never signs in.
#   --check        Only report what is installed.
#   --yes, -y      Do not ask before installing. Without a terminal the installer never asks.
#   --no-login     Do not sign in.

# The braces keep the installer's functions and variables out of the session that runs it through iex. They also make
# PowerShell refuse a script whose download stopped halfway, because the closing brace is missing
& {
param($installerCommand)

# A profile may turn strict mode on, and then things this script relies on become errors. This setting ends with the braces
Set-StrictMode -Off

# --- Versions ---------------------------------------------------------------------------------------

$DOTNET_SDK_MAJOR = 10
$DOTNET_SDK_VERSION = "10.0.405"
$NODE_MAJOR = 26
$NODE_VERSION = "26.15.1"

# --- Locations of a per-user install ---------------------------------------------------------------

$DotnetUserRoot = Join-Path $env:LOCALAPPDATA "Microsoft\dotnet"
$NodeUserRoot = Join-Path $env:LOCALAPPDATA "Ikon\node"
$GitUserRoot = Join-Path $env:LOCALAPPDATA "Programs\Git"
$DotnetToolsDir = Join-Path $env:USERPROFILE ".dotnet\tools"
# The 64-bit Program Files, also when a 32-bit PowerShell runs the script
$ProgramFiles64 = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }

$Agents = "claude", "codex", "agy"
# The agents 'ikon install skills' adds the IKON plugin to
$PluginAgents = $Agents + "copilot"

# What the functions share during a run. Persist: nothing is written to the user's environment before the person has
# said yes. Failure and FailureCode: the reason the first component failed and, for a program reading the result, its
# code: restricted or smart-app-control
$shared = @{ Json = $false; CheckOnly = $false; Persist = $false; StartPath = $env:Path; AddedPaths = @() }

# Said when this computer's administrators restrict which programs may run (AppLocker or App Control
# for Business), as school and company laptops often do
$RestrictedMessage = "This computer's administrators do not allow programs in your own folders to run, and the installer puts the IKON tool there. " +
    "Ask your IT support to allow it. IKON Studio runs in the browser and needs nothing installed"

function Install-Ikon {
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $shared.Temp = Join-Path ([IO.Path]::GetTempPath()) ("ikon-install-" + [guid]::NewGuid().ToString("N"))
    $shared.Log = "$($shared.Temp).log"
    $shared.Colors = Get-Palette

    # --- Options ------------------------------------------------------------------------------------

    $machine = $false
    $yes = $false
    $login = $true

    for ($i = 0; $i -lt $args.Count; $i++) {
        switch ($args[$i]) {
            "--machine" { $machine = $true }
            "--format" { $i++; if ($args[$i] -ne "json") { return (Stop-Usage "--format takes json") }; $shared.Json = $true }
            "--format=json" { $shared.Json = $true }
            "--check" { $shared.CheckOnly = $true }
            { $_ -in "--yes", "-y" } { $yes = $true }
            "--no-login" { $login = $false }
            default { return (Stop-Usage "Unknown option '$($args[$i])'") }
        }
    }

    $scope = if ($machine) { "machine" } else { "user" }
    $interactive = -not $shared.Json -and $env:CI -ne "true" -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected

    # A global.json in the current folder could pin an SDK this machine does not have
    Push-Location $env:USERPROFILE
    $savedVariables = @{}
    foreach ($name in "DOTNET_NOLOGO", "DOTNET_GENERATE_ASPNET_CERTIFICATE", "IKON_CALLER") { $savedVariables[$name] = [Environment]::GetEnvironmentVariable($name) }
    $env:DOTNET_NOLOGO = "1"
    # The sign-in then leaves out its own next steps, which Write-Next prints
    if (-not $env:IKON_CALLER) { $env:IKON_CALLER = "ikon-installer" }
    # Stops .NET's first run from making the development certificate in the middle of the tool install. The
    # certificate step at the end makes it
    $env:DOTNET_GENERATE_ASPNET_CERTIFICATE = "false"

    try {
        $null = New-Item -ItemType Directory $shared.Temp
        Use-UserInstalls

        # --- Check what is installed ----------------------------------------------------------------

        Write-Logo
        Say "IKON tool installer" Value
        Say ""

        $before = Get-AllComponents
        if ($shared.CheckOnly) {
            Write-Components $before
            return (Complete-Run $before)
        }
        $updates = @($before | Where-Object { Test-UpdateNeeded $_ } | ForEach-Object { $_.component })
        Write-Components $before $scope $updates

        $missing = @($before | Where-Object { $_.status -ne "ok" } | ForEach-Object { $_.component })
        Emit ([ordered]@{ event = "plan"; install = $missing; scope = $scope })

        Say ""
        Say $(if ($machine) { "This install is for every user and needs administrator rights" } else { "This install is for your user account only and needs no administrator rights" }) Value

        $changes = @("updates your PATH")
        if (Test-AnyAgent $PluginAgents) { $changes += "adds the IKON plugin to your coding agents" }
        # Trusting the certificate needs a person to approve it, and the tool packages, which come with the sign-in
        if ($interactive -and ($login -or (Test-SignInFile))) { $changes += "trusts an HTTPS development certificate" }
        Say "The installer also $(Join-Words $changes)"

        if ($interactive -and -not $yes) {
            $question = if ($missing) { "Install" } else { "Update the IKON tool" }
            if ($login -and -not (Test-SignInFile)) { $question += " and sign in" }
            Write-Styled "$question`? " ""
            Write-Styled "[y/n]" Accent
            Write-Styled ": " ""
            if ((Read-Host) -notmatch '^[Yy]') {
                Say "Cancelled. Nothing was installed"
                return 1
            }
        }

        $shared.Persist = $true
        Use-UserInstalls

        # The IKON tool comes from dotnet tool, so only the other three need winget
        $prerequisites = @($missing | Where-Object { $_ -ne "ikon" })
        if ($machine -and $prerequisites -and -not (Get-Command winget -ErrorAction SilentlyContinue)) {
            throw "--machine needs winget. Install App Installer from the Microsoft Store, or run without --machine"
        }

        Say ""

        # --- Install the prerequisites --------------------------------------------------------------

        # A failed .NET install ends the run, because the IKON tool runs on .NET. After a failed Node.js or Git
        # install the rest is still installed
        foreach ($id in $prerequisites) {
            Step $id "start" "Installing $($Names[$id])"

            try {
                if ($machine) { Install-WithWinget $id } else { & "Install-$id-User" }
                $after = Get-Component $id
                if ($after.status -ne "ok") {
                    throw "$($Names[$id]) is still $($after.status) after the install. Open a new terminal and run the installer again"
                }
            } catch {
                if ($id -eq "dotnet") { throw }
                $reason, $code = Get-Failure $_.Exception
                Step $id "failed" $reason
                if (-not $shared.Failure) {
                    $shared.Failure = $reason
                    $shared.FailureCode = $code
                }
                continue
            }
            Step $id "done" "$($Names[$id]) $($after.version) installed"
            if (-not $machine) { Write-ShadowWarning $id }
        }

        # --- Update what an earlier run installed ---------------------------------------------------
        # Not fatal: the older version still works

        foreach ($id in $updates) {
            Step $id "start" "Updating $($Names[$id])"
            try {
                if ($id -eq "dotnet") { Install-dotnet-User -Update } else { Install-node-User }
                $after = Get-Component $id
                if (Test-UpdateNeeded $after) { throw "The version is still $($after.version)" }
                Step $id "done" "$($Names[$id]) $($after.version) installed"
            } catch {
                Step $id "warning" "$($Names[$id]) was not updated: $($_.Exception.Message)"
            }
        }

        # --- The IKON tool: update, install, or reinstall ---------------------------------------

        Step "ikon" "start" "Installing the IKON tool"
        Install-IkonTool
        Step "ikon" "done" "IKON tool $(Get-ToolVersion ikon) installed"

        # --- The tool packages --------------------------------------------------------------------
        # Signing in installs them. When somebody is signed in already, this run reinstalls them, which repairs
        # a broken install

        $signedIn = Test-SignedIn
        if ($signedIn) {
            # The tool also reinstalls a broken package itself
            Invoke-IkonStep "packages" "Reinstalling the IKON tool packages" "IKON tool packages reinstalled" `
                "The IKON tool packages could not be reinstalled. Run 'ikon self update' to try again" @("self", "update")
        } elseif ($login -and $interactive) {
            # The tool says what to do and whether it worked, as a block of its own
            Say ""
            # For a coding agent the command only prints a link and exits 0, so the sign-in is checked too
            if ((Invoke-Attached ikon @("--disable-auto-update", "login")) -eq 0 -and (Test-SignedIn)) {
                $signedIn = $true
                Say ""
            } else {
                Step "login" "warning" "Not signed in. Run 'ikon login' to finish the install"
            }
        } else {
            Step "packages" "skipped" "Run 'ikon login' to sign in and finish the install"
        }

        # --- The IKON plugin, which teaches the coding agents here to build IKON apps -----------
        # Not fatal: an agent works without the plugin, and running 'ikon install skills' adds it later.
        # Running this installer again updates it

        if (Test-AnyAgent $PluginAgents) {
            Invoke-IkonStep "skills" "Adding the IKON plugin to your coding agents" "IKON plugin added to your coding agents" `
                "The IKON plugin could not be added to every coding agent. Run 'ikon install skills' to try again" @("install", "skills")
        }

        # --- HTTPS development certificate for apps run locally ---------------------------------

        if ($interactive -and $signedIn) {
            Invoke-IkonStep "certificate" "Trusting the HTTPS development certificate (Windows asks you to confirm)" "HTTPS development certificate trusted" `
                "HTTPS development certificate not trusted. Run 'ikon install certificate' to try again" @("install", "certificate")
        } elseif ($env:CI -eq "true") {
            $null = Invoke-Quietly dotnet @("dev-certs", "https")
        }

        $after = Get-AllComponents
        if ($after | Where-Object { $_.status -ne "ok" }) {
            Say ""
            Write-Components $after
        }
        if ($shared.Failure) {
            Say ""
            Say "Not finished: $($shared.Failure)" Bad
        } elseif (-not $shared.Json) {
            Write-Next
        }
        return (Complete-Run $after $signedIn)
    } catch {
        # The code says why this error stopped the run, whatever an earlier component's failure was
        $message, $code = Get-Failure $_.Exception
        Say $message Bad
        Emit ([ordered]@{ event = "result"; ok = $false; code = $code; message = $message })
        Save-Outcome $false $code $false @()
        return 1
    } finally {
        # Ends the spinner, and sets the shell's prompt apart from the last line
        Say ""
        Remove-Item -LiteralPath $shared.Temp -Recurse -Force -ErrorAction SilentlyContinue
        if (-not $shared.KeepLog) { Remove-Item -LiteralPath $shared.Log -ErrorAction SilentlyContinue }
        foreach ($name in $savedVariables.Keys) { [Environment]::SetEnvironmentVariable($name, $savedVariables[$name]) }
        Pop-Location
    }
}

# --- Output: text for people, JSON events for programs --------------------------------------------

$Names = [ordered]@{ dotnet = ".NET SDK"; node = "Node.js"; git = "Git"; ikon = "IKON tool" }

# The output follows the IKON tool's own (docs/specs/ikon-tool-design-spec.md, "Output design"): a green check
# mark before what finished, a pink mark before work under way, yellow for what the person has to look at, red
# for the error that ends the run, and pink for a command to type, which a message has in single quotes
function Say([string]$text, [string]$style = "", [string]$mark = "", [string]$markStyle = "") {
    Stop-Progress
    if ($shared.Json) { [Console]::Error.WriteLine($text); return }
    # Redirected output has no color to set a command apart, and its old code page has none of the marks
    if ([Console]::IsOutputRedirected) { Write-Host $text; return }
    if ($mark) { Write-Styled "$mark " $markStyle }
    Write-Text $text $style "'(ikon [^']*)'"
    Write-Host ""
}

# Writes text, with each command in it, the first group of $commands, in the color of something to type
function Write-Text([string]$text, [string]$style, [string]$commands) {
    $parts = $text -split $commands
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ($parts[$i]) { Write-Styled $parts[$i] $(if ($i % 2) { "Accent" } else { $style }) }
    }
}

# The palette of the IKON tool (ToolOutput.cs) for the theme the person chose in it, which is looked for in the order
# the tool reads it (ToolTheme)
function Get-Palette {
    $colors = @{ Accent = "38;2;255;91;160"; Brand = "38;2;219;23;110"; Attention = "93"; Good = "32"; Bad = "91"; Value = "1"; Detail = "2" }
    $light = @{ Accent = "38;2;179;16;90"; Attention = "38;2;181;71;7"; Good = "38;2;5;118;71"; Bad = "38;2;179;34;24" }
    $theme = $env:IKON_THEME
    $folder = Get-IkonDataFolder
    if (-not $theme -and $folder) {
        try {
            $theme = ([IO.File]::ReadAllText((Join-Path $folder "theme.json")) | ConvertFrom-Json).theme
        } catch {
            # No theme was chosen, so the colors are the dark theme's
            $null = $_
        }
    }
    if ($theme -eq "light") {
        foreach ($style in $light.Keys) { $colors[$style] = $light[$style] }
    }
    return $colors
}

# Writes without a line break, in the nearest console color where the console does not show the tool's own
function Write-Styled([string]$text, [string]$style) {
    $color = @{ Accent = "Magenta"; Brand = "Magenta"; Attention = "Yellow"; Good = "DarkGreen"; Bad = "Red"; Detail = "DarkGray" }[$style]
    if ($style -and $Host.UI.SupportsVirtualTerminal -and -not [Console]::IsOutputRedirected) {
        $escape = [char]27
        Write-Host "$escape[$($shared.Colors[$style])m$text$escape[0m" -NoNewline
    } elseif ($color) {
        Write-Host $text -ForegroundColor $color -NoNewline
    } else {
        Write-Host $text -NoNewline
    }
}

# The IKON wordmark, with its O in the brand's pink. Windows PowerShell reads a saved copy of this script in the
# old code page, so the drawing is in ASCII here: # is a full block, ^ its upper half and _ its lower half
function Write-Logo {
    if ($shared.Json -or [Console]::IsOutputRedirected -or $Host.UI.RawUI.WindowSize.Width -lt 40) { return }
    Write-Host ""
    foreach ($row in @(
            @("##   ##  _#^  ", " _####_ ", "   ##_   ##"),
            @("##   ##_#^    ", "##    ##", "   ####_ ##"),
            @("##   ##^#_    ", "##    ##", "   ## ^####"),
            @("##   ##  ^#_  ", " ^####^ ", "   ##   ^##"))) {
        $blocks = $row | ForEach-Object { $_.Replace("#", [string][char]0x2588).Replace("^", [string][char]0x2580).Replace("_", [string][char]0x2584) }
        Write-Styled $blocks[0] ""
        Write-Styled $blocks[1] Brand
        Write-Styled $blocks[2] ""
        Write-Host ""
    }
    Write-Host ""
}

# Shows a line with the IKON tool's spinner until the next line is written. The installer waits for the program
# it runs, so a runspace of its own turns the spinner. It writes through the host, because [Console] would write
# the marks in the old code page. A line that would wrap, and a console without escape codes, get a mark that stands still
function Start-Progress([string]$text) {
    $mark = [string][char]0x280B
    if ($shared.Json -or [Console]::IsOutputRedirected -or -not $Host.UI.SupportsVirtualTerminal -or $text.Length + 3 -gt $Host.UI.RawUI.WindowSize.Width) {
        Say $text "" $mark Accent
        return
    }
    Write-Styled "$mark " Accent
    Write-Host $text -NoNewline
    $stop = [Threading.ManualResetEvent]::new($false)
    $shell = [PowerShell]::Create().AddScript({
        param($ui, $stop, $color)
        $escape = [char]27
        $frames = 0x280B, 0x2819, 0x2839, 0x2838, 0x283C, 0x2834, 0x2826, 0x2827, 0x2807, 0x280F
        for ($i = 1; -not $stop.WaitOne(80); $i++) {
            $ui.Write("$escape[?25l`r$escape[${color}m$([char]$frames[$i % $frames.Count])$escape[0m")
        }
    }).AddArgument($Host.UI).AddArgument($stop).AddArgument($shared.Colors.Accent)
    $shared.Progress = @{ Stop = $stop; Shell = $shell; Run = $shell.BeginInvoke() }
}

# Ends the spinner. Its line stays, for what is written under it, or goes when the step's result takes its place
function Stop-Progress([switch]$clear) {
    if (-not $shared.Progress) { return }
    $progress = $shared.Progress
    $shared.Progress = $null
    $null = $progress.Stop.Set()
    try { $null = $progress.Shell.EndInvoke($progress.Run) } catch { $null = $_ <# only the spinner is lost #> }
    $progress.Shell.Dispose()
    $escape = [char]27
    if ($clear) { Write-Host "`r$escape[2K$escape[?25h" -NoNewline } else { Write-Host "$escape[?25h" }
}

function Emit($event) {
    if (-not $shared.Json) { return }
    # The console's old code page would garble a letter such as the u-umlaut of a user name, so those are escaped
    $json = [regex]::Replace(($event | ConvertTo-Json -Compress -Depth 5), '[^\x00-\x7F]', { param($letter) '\u{0:x4}' -f [int]$letter.Value[0] })
    [Console]::Out.WriteLine($json)
}

# One step of the install: start, done, skipped, warning or failed. A thrown error ends the run instead
function Step([string]$id, [string]$state, [string]$message) {
    Emit ([ordered]@{ event = "step"; step = $id; state = $state; message = $message })
    Stop-Progress -clear
    switch ($state) {
        "start" { Start-Progress $message }
        "done" { Say $message "" ([string][char]0x2713) Good }
        "skipped" { Say $message Detail }
        "warning" { Say $message Attention }
        "failed" { Say $message Attention ([string][char]0x2717) Attention }
    }
}

# A step that runs the IKON tool, and whose failure does not end the run
function Invoke-IkonStep([string]$id, [string]$start, [string]$finished, [string]$warning, [string[]]$arguments) {
    Step $id "start" $start
    if ((Invoke-Ikon $arguments) -eq 0) { Step $id "done" $finished } else { Step $id "warning" $warning }
}

# Lists the components. With a $scope, user or machine, one that is not ready gets the folder it will be installed in
function Write-Components($components, [string]$scope, [string[]]$updates) {
    $width = ($components | ForEach-Object { (Get-StateText $_).Length } | Measure-Object -Maximum).Maximum
    $plain = $shared.Json -or [Console]::IsOutputRedirected
    foreach ($c in $components) {
        $ready = $c.status -eq "ok"
        $state = Get-StateText $c
        $note = ""
        if ($ready -and $updates -contains $c.component) { $note = "  will be updated" }
        if (-not $ready -and $scope) {
            $state = $state.PadRight($width)
            $note = "  " + (Get-InstallFolder $c.component $scope)
        }
        $name = "{0,-10} " -f $Names[$c.component]
        if ($plain) { Say "$name$state$note"; continue }
        if ($ready) { Write-Styled "$([char]0x2713) " Good } else { Write-Styled "! " Attention }
        Write-Styled $name $(if (-not $ready) { "Attention" })
        Write-Styled $state $(if ($ready) { "Value" } else { "Attention" })
        Write-Styled $note $(if ($note) { "Detail" })
        Write-Host ""
    }
}

# The version, and the status of a component that is not ready. With --format json the status is always there
function Get-StateText($component) {
    if ($component.status -eq "ok" -and -not $shared.Json) { return $component.version }
    return "$($component.version) $($component.status)".Trim()
}

function Get-InstallFolder([string]$id, [string]$scope) {
    # The IKON tool is a .NET global tool, which every user has their own copy of
    if ($id -eq "ikon") { return $DotnetToolsDir }
    # Git's installer installs for every user when an administrator runs it
    $administrator = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($scope -eq "machine" -or ($id -eq "git" -and $administrator)) {
        return Join-Path $ProgramFiles64 @{ dotnet = "dotnet"; node = "nodejs"; git = "Git" }[$id]
    }
    return @{ dotnet = $DotnetUserRoot; node = $NodeUserRoot; git = $GitUserRoot }[$id]
}

function Complete-Run($components, [bool]$signedIn = $false) {
    $ok = -not ($components | Where-Object { $_.status -ne "ok" })
    # Not $agents, which to PowerShell is the same variable as $Agents
    $found = [ordered]@{}
    foreach ($id in $Agents) { $found[$id] = Test-Agent $id }
    $found["claudeDesktop"] = Test-ClaudeDesktop
    Emit ([ordered]@{ event = "result"; ok = $ok; signedIn = $signedIn; components = @($components); paths = @($shared.AddedPaths); agents = $found; code = $shared.FailureCode; message = $shared.Failure })
    Save-Outcome $ok $shared.FailureCode $signedIn $components
    if ($ok) { return 0 } else { return 1 }
}

# The IKON tool's data folder, or null in a sandbox, because a sandboxed run must not touch the user's real one
function Get-IkonDataFolder {
    if ($env:IKON_SANDBOX_ROOT) { return $null }
    $base = if ($env:IKON_DATA_DIR) { $env:IKON_DATA_DIR } else { $env:LOCALAPPDATA }
    if (-not $base) { return $null }
    return Join-Path $base "ikon"
}

# Saves the result, without its message or any path, in the tool's data folder. The IKON tool sends it
# once if this computer's user agrees to usage reports (tool_installed in docs/specs/platform-events-spec.md).
function Save-Outcome([bool]$ok, $code, [bool]$signedIn, $components) {
    $folder = Get-IkonDataFolder
    if ($shared.CheckOnly -or -not $folder) { return }
    try {
        $null = New-Item -ItemType Directory -Force -Path $folder
        $outcome = [ordered]@{
            ok = $ok
            code = $code
            signedIn = $signedIn
            components = @($components | ForEach-Object { [ordered]@{ component = $_.component; status = $_.status; version = $_.version } })
            installer = "install-ikon.ps1"
            finishedAt = (Get-Date).ToUniversalTime().ToString("o")
        }
        [IO.File]::WriteAllText((Join-Path $folder "install-outcome.json"), ($outcome | ConvertTo-Json -Compress -Depth 4))
    } catch {
        # This loses only the report. The install has already given its result.
        $null = $_
    }
}

# What to do next, laid out as the IKON tool's own Next blocks: a yellow heading and numbered steps.
# A command is written in braces and shown highlighted.
function Write-Next {
    $steps = @()
    # Run as a file, this script cannot change the PATH of the terminal that started it. Run through iex,
    # it shares that terminal's PATH, which already has every change
    if ($runAsFile -and @("ikon", "dotnet", "node", "git" | Where-Object { -not (Test-OnPath $shared.StartPath $_) }).Count -gt 0) {
        $steps += "Open a new terminal"
    }
    if (-not (Test-AnyAgent $Agents)) { $steps += "Install a coding agent: {ikon agent list} shows how" }
    $steps += "Make a folder for your IKON apps: {mkdir ikon-apps; cd ikon-apps}"
    $steps += "Start your coding agent there and describe your app"

    Say ""
    Say "Next" Attention
    for ($i = 0; $i -lt $steps.Count; $i++) {
        Write-Styled "  $($i + 1). " ""
        Write-Text $steps[$i] "" '\{([^}]*)\}'
        Write-Host ""
    }
}

# An error's message, and its code for a program reading the result. The error Windows gives when it refuses to run a
# program the installer just put in the user's folders gets an explanation. Smart App Control, which a home PC can
# have on with no administrator, refuses with the same code as an administrator's App Control rule, so its own state
# decides which it was
function Get-Failure([Exception]$exception) {
    $message = $exception.Message
    # Windows writes the error's text in its own language, so the error's number is checked too
    $numbers = @(for ($e = $exception; $e; $e = $e.InnerException) { $e.NativeErrorCode })
    $groupPolicy = $numbers -contains 1260 -or $message -match "blocked by group policy|0x800704EC"
    if (-not $groupPolicy -and $numbers -notcontains 4551 -and $message -notmatch "Application Control policy|0x800711C7") {
        return $message, $exception.Data["code"]
    }
    $message = $message.TrimEnd(".")
    $smartAppControl = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy" -ErrorAction SilentlyContinue).VerifiedAndReputablePolicyState
    if ($smartAppControl -eq 1 -and -not $groupPolicy) {
        return "$message. Windows' Smart App Control blocked it. It can take hours to allow a new file, so run the installer again later", "smart-app-control"
    }
    return "$message. $RestrictedMessage", "restricted"
}

function Stop-Usage([string]$message) {
    Say "$message. Options: --machine, --format json, --check, --yes, --no-login" Bad
    return 2
}

# --- Running other programs ----------------------------------------------------------------------

# Runs the IKON tool for a step and returns its exit code. The step's own lines say what it did, so the tool's
# output goes to the log, and with --format json to stderr, so stdout carries nothing but events.
function Invoke-Ikon([string[]]$arguments) {
    $arguments = @("--disable-auto-update") + $arguments
    if (-not $shared.Json) { return Invoke-Quietly ikon $arguments }
    return Invoke-Program ikon $arguments { process { [Console]::Error.WriteLine("$_") } }
}

# Runs an installer with its output kept in a log. Returns the exit code.
function Invoke-Logged([string]$exe, [string[]]$arguments) {
    return Invoke-Program $exe $arguments { process { "$_" | Add-Content $shared.Log -Encoding UTF8 } }
}

# Runs a program, gives each line it prints to $output, and returns its exit code
function Invoke-Program([string]$exe, [string[]]$arguments, [scriptblock]$output) {
    # A line on stderr is not an error
    $ErrorActionPreference = "Continue"
    $encoding = [Console]::OutputEncoding
    try {
        # PowerShell reads a program's output in the console's old code page, which garbles the check marks of the
        # IKON tool and the names other programs print
        try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { $null = $_ <# no console, so nothing to set #> }
        & $exe @arguments *>&1 | & $output
        return $LASTEXITCODE
    } finally {
        try { [Console]::OutputEncoding = $encoding } catch { $null = $_ <# as above #> }
    }
}

# Runs an installer the same way, and shows the end of the log when it fails
function Invoke-Quietly([string]$exe, [string[]]$arguments) {
    $code = Invoke-Logged $exe $arguments
    if ($code -ne 0) { Write-LogTail }
    return $code
}

function Write-LogTail {
    $shared.KeepLog = $true
    Get-Content $shared.Log -Tail 20 -Encoding UTF8 -ErrorAction SilentlyContinue | ForEach-Object { Say $_ Detail }
    Say "Full output: $($shared.Log)" Detail
}

# Runs a program and returns what it printed on stdout, or $null when it fails, cannot start or is not installed
function Invoke-Capture([string]$exe, [string[]]$arguments) {
    $ErrorActionPreference = "Continue"
    try {
        $text = & $exe @arguments 2>$null | Out-String
        if ($LASTEXITCODE -eq 0) { return $text }
    } catch {
        # PowerShell could not start it, so there is nothing to read
        $null = $_
    }
    return $null
}

# Runs a program on this console, for one that talks to the person (sign-in)
function Invoke-Attached([string]$exe, [string[]]$arguments) {
    Stop-Progress
    $process = Start-Process -FilePath (Get-Command $exe).Source -ArgumentList $arguments -NoNewWindow -PassThru
    # Without the handle, PowerShell 5.1 loses the exit code. Start-Process -Wait would also wait for the browser
    # that the sign-in opens
    $null = $process.Handle
    Wait-Process -InputObject $process
    return $process.ExitCode
}

# Joins words into a list such as "a, b and c"
function Join-Words([string[]]$words) {
    if ($words.Count -lt 2) { return "$words" }
    return ($words[0..($words.Count - 2)] -join ", ") + " and " + $words[-1]
}

# --- Checking the components ---------------------------------------------------------------------

function Get-ToolVersion([string]$command) {
    $text = Invoke-Capture $command @("--version")
    if ($text -and $command -eq "dotnet") { return Get-DotnetVersion "dotnet" }
    if ("$text" -match '\d+\.\d+(\.\d+)*') { return $Matches[0] }
    return $null
}

# The newest .NET SDK that the IKON tool can use. A newer major version does not count, because the tool does not
# run on it. Without a usable one this returns an older version, or $null
function Get-DotnetVersion([string]$dotnet) {
    $sdks = @([regex]::Matches("$(Invoke-Capture $dotnet @("--list-sdks"))", '(?m)^\d+\.\d+\.\d+[^ ]*') | ForEach-Object { $_.Value })
    $usable = @($sdks | Where-Object { $_ -like "$DOTNET_SDK_MAJOR.*" })
    if ($usable.Count -eq 0) { $usable = @($sdks | Where-Object { [int]($_.Split('.')[0]) -lt $DOTNET_SDK_MAJOR }) }
    if ($usable.Count -gt 0) { return $usable[-1] }
    return $null
}

# Whether the .NET SDK or Node.js in use is this installer's own copy and older than the version it installs now.
# Nothing else updates that copy, so it would miss security fixes
function Test-UpdateNeeded($component) {
    $id = $component.component
    $exe = @{ dotnet = Join-Path $DotnetUserRoot "dotnet.exe"; node = Join-Path $NodeUserRoot "node.exe" }[$id]
    $wanted = @{ dotnet = $DOTNET_SDK_VERSION; node = $NODE_VERSION }[$id]
    $command = Get-Command $id -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command -or $command.Source -ne $exe) { return $false }
    return $component.status -eq "ok" -and [version]($component.version -replace '-.*$') -lt [version]$wanted
}

function Get-Component([string]$id) {
    $version = Get-ToolVersion $id
    $required = @{ dotnet = $DOTNET_SDK_MAJOR; node = $NODE_MAJOR }[$id]
    $status = if (-not $version) { "missing" } elseif ($required -and [int]($version.Split('.')[0]) -lt $required) { "outdated" } else { "ok" }
    Emit ([ordered]@{ event = "detect"; component = $id; version = $version; status = $status })
    return [pscustomobject][ordered]@{ component = $id; version = $version; status = $status }
}

function Get-AllComponents {
    foreach ($id in $Names.Keys) { Get-Component $id }
}

# Whether the tool's sign-in file, login.json in its data folder, is in any folder the tool may keep it in:
# IKON_DATA_DIR, %LOCALAPPDATA%, then the tool's fallbacks. Without it nobody is signed in. A sandboxed tool keeps
# its data under IKON_SANDBOX_ROOT, where only the tool knows the path, so this returns true and the tool is asked
function Test-SignInFile {
    if ($env:IKON_SANDBOX_ROOT) { return $true }
    foreach ($folder in @($env:IKON_DATA_DIR, $env:LOCALAPPDATA, $env:APPDATA, $env:USERPROFILE, $env:HOME)) {
        if ($folder -and (Test-Path -LiteralPath (Join-Path $folder "ikon\login.json") -PathType Leaf)) { return $true }
    }
    return $false
}

# Asks the tool only when its sign-in file exists, because the tool's first start on Windows takes up to ten seconds
function Test-SignedIn {
    if (-not (Test-SignInFile)) { return $false }
    $text = Invoke-Capture ikon @("--disable-auto-update", "status", "--format", "json")
    try {
        $status = $text | ConvertFrom-Json
        return [bool]($status.environments | Where-Object { $_.state -in "logged-in", "renewal-failed" })
    } catch {
        # An ikon that cannot report its status has no usable sign-in either
        return $false
    }
}

# --- Coding agents, for the Next steps and IKON Desktop -------------------------------------------

# On PATH, or in a folder an installer puts it in that this PATH may not include yet: Claude Code's own installer,
# npm's global folder, 'ikon install' when that folder is not writable, and Antigravity's installer
function Test-Agent([string]$name) {
    if (Get-Command $name -ErrorAction SilentlyContinue) { return $true }
    return Test-OnPath ((Join-Path $env:USERPROFILE ".local\bin"), (Join-Path $env:APPDATA "npm"), (Join-Path $env:LOCALAPPDATA "ikon-toolchains\npm"), (Join-Path $env:LOCALAPPDATA "agy\bin") -join ';') $name
}

function Test-AnyAgent([string[]]$ids) {
    return @($ids | Where-Object { Test-Agent $_ }).Count -gt 0
}

# An older per-user installer, or the Store package the current installer registers, as the IKON
# tool's own check finds it
function Test-ClaudeDesktop {
    if (Test-Path (Join-Path $env:LOCALAPPDATA "AnthropicClaude\claude.exe")) { return $true }
    $packages = "HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\Repository\Packages"
    return [bool](Get-ChildItem $packages -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like "Claude_*pzs8sxrjxfjjc" })
}

# Whether a command is in one of the folders of a PATH value
function Test-OnPath([string]$path, [string]$name) {
    foreach ($folder in $path -split ';' | Where-Object { $_ }) {
        foreach ($extension in ".exe", ".cmd", ".bat", ".ps1") {
            if ([IO.File]::Exists("$([Environment]::ExpandEnvironmentVariables($folder).TrimEnd('\'))\$name$extension")) { return $true }
        }
    }
    return $false
}

# --- Paths --------------------------------------------------------------------------------------

# Finds an earlier run's per-user installs, even from a window opened before that run, and puts them back on PATH if
# the user environment lost them. A version that is too old is left off PATH, because it would be found before a newer
# copy installed for every user.
function Use-UserInstalls {
    $dotnet = Get-DotnetVersion (Join-Path $DotnetUserRoot "dotnet.exe")
    if ($dotnet -and [int]($dotnet.Split('.')[0]) -ge $DOTNET_SDK_MAJOR) {
        if ($shared.Persist) { [Environment]::SetEnvironmentVariable("DOTNET_ROOT", $DotnetUserRoot, "User") }
        $env:DOTNET_ROOT = $DotnetUserRoot
        Add-UserPath $DotnetUserRoot
    }
    $node = Invoke-Capture (Join-Path $NodeUserRoot "node.exe") @("--version")
    if ($node -and [int]($node.TrimStart('v').Split('.')[0]) -ge $NODE_MAJOR) {
        Add-UserPath $NodeUserRoot
    }
    if (Test-Path (Join-Path $DotnetToolsDir "ikon.exe")) {
        Add-UserPath $DotnetToolsDir
    }
}

# Puts a folder first on the user's own PATH, which needs no administrator, and on this session's.
# The user PATH is read and written raw: SetEnvironmentVariable would store every %VAR% in the user PATH expanded, so an
# entry like %JAVA_HOME%\bin would stop following JAVA_HOME for good
function Add-UserPath([string]$folder) {
    if ($shared.Persist) {
        $key = Get-Item "HKCU:\Environment"
        $raw = $key.GetValue("Path", "", "DoNotExpandEnvironmentNames")
        $entries = @($raw -split ';' | Where-Object { $_ -and [Environment]::ExpandEnvironmentVariables($_) -ne $folder })
        $updated = (@($folder) + $entries) -join ';'
        if ($updated -ne $raw) {
            Set-ItemProperty "HKCU:\Environment" -Name Path -Value $updated -Type ExpandString
            Send-EnvironmentChange
        }
        if ($shared.AddedPaths -notcontains $folder) { $shared.AddedPaths += $folder }
    }
    $env:Path = "$folder;" + (($env:Path -split ';' | Where-Object { $_ -ne $folder }) -join ';')
}

# Tells Explorer that the environment changed, as SetEnvironmentVariable does after its own registry write, so a
# terminal opened from Explorer gets the new PATH without signing out
function Send-EnvironmentChange {
    if (-not ("IkonInstall.Environment" -as [type])) {
        Add-Type -Namespace IkonInstall -Name Environment -MemberDefinition @'
[DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
'@
    }
    $result = [UIntPtr]::Zero
    $null = [IkonInstall.Environment]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, "Environment", 2, 5000, [ref]$result)
}

# Windows puts the machine PATH before the user's, so an older copy installed for every user wins
# in new terminals over the one just installed here
function Write-ShadowWarning([string]$id) {
    # Join-Path and Test-Path would throw for an entry on a drive that is gone
    $folder = [Environment]::GetEnvironmentVariable("Path", "Machine") -split ';' |
        Where-Object { [IO.File]::Exists("$($_.TrimEnd('\'))\$id.exe") } | Select-Object -First 1
    if (-not $folder) { return }
    $exe = "$($folder.TrimEnd('\'))\$id.exe"
    $message = "New terminals still run the $($Names[$id]) in $folder. Run the installer with --machine to "
    switch ($id) {
        "dotnet" { $message += "add .NET SDK $DOTNET_SDK_MAJOR to it" }
        "git" {
            # An administrator's install of Git goes into this folder itself
            if ((Get-Command git -ErrorAction SilentlyContinue).Source -eq $exe) { return }
            $message += "update it"
        }
        "node" {
            # The IKON tool puts the user's Node.js first for everything it starts, so only an older
            # copy for every user is worth a warning, and only terminals outside ikon still run it
            $version = (Get-Item $exe).VersionInfo.ProductVersion
            $major = ("$version" -split '\.')[0] -as [int]
            if (-not $major -or $major -ge $NODE_MAJOR) { return }
            $message = "New terminals still run Node.js $version from $folder. ikon commands use $NODE_VERSION"
            if ($folder.TrimEnd('\') -eq (Join-Path $ProgramFiles64 "nodejs")) { $message += ". Run the installer with --machine to update it" }
        }
    }
    Step $id "warning" $message
}

# Reloads PATH after an installer changed it in the registry, keeping this session's own entries first
function Update-SessionPath {
    $registry = @([Environment]::GetEnvironmentVariable("Path", "Machine"), [Environment]::GetEnvironmentVariable("Path", "User")) -join ';'
    $env:Path = (@($env:Path -split ';') + @($registry -split ';') | Where-Object { $_ } | Select-Object -Unique) -join ';'
}

# --- Installing for this user ----------------------------------------------------------------------

# Ends the step unless the file has a valid signature by that publisher
function Assert-Signature([string]$file, [string]$publisher) {
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne "Valid" -or $signature.SignerCertificate.Subject -notmatch "(^|, )O=`"?$([regex]::Escape($publisher))`"?(,|$)") {
        throw "The download $(Split-Path $file -Leaf) is not signed by $publisher"
    }
}

# x64 or arm64, also when a 32-bit PowerShell runs the script
function Get-Architecture {
    $processor = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch ($processor) {
        "ARM64" { return "arm64" }
        "AMD64" { return "x64" }
        default { throw "The installer does not support this processor ($processor)" }
    }
}

# Runs an action, and tries again twice when it fails
function Invoke-WithRetry([scriptblock]$action) {
    for ($try = 1; ; $try++) {
        try {
            & $action
            return
        } catch {
            if ($try -eq 3) { throw }
            Start-Sleep -Seconds 2
        }
    }
}

function Save-Download([string]$url, [string]$file) {
    Invoke-WithRetry { Invoke-WebRequest $url -OutFile $file -UseBasicParsing }
}

# Microsoft's script leaves every version folder that exists as it is, so a half-written one from an interrupted run
# would never be repaired. This removes an SDK that .NET does not list and, when .NET does not run at all, the newest
# version folders
function Remove-BrokenDotnet {
    $exe = Join-Path $DotnetUserRoot "dotnet.exe"
    if (-not (Test-Path -LiteralPath $exe)) { return }
    $listed = Invoke-Capture $exe @("--list-sdks")
    if ($listed) {
        Get-ChildItem (Join-Path $DotnetUserRoot "sdk") -Directory -Filter "$DOTNET_SDK_MAJOR.*" -ErrorAction SilentlyContinue |
            Where-Object { "`n$listed" -notlike "*`n$($_.Name) *" } | Remove-Item -Recurse -Force
    }
    # Run outside the home folder, where a global.json that asks for another SDK would make .NET look broken
    Push-Location $env:SystemRoot
    try { $version = Invoke-Capture $exe @("--version") } finally { Pop-Location }
    if ($version) { return }
    $kinds = @("sdk", "host\fxr", "templates", "sdk-manifests" | ForEach-Object { Join-Path $DotnetUserRoot $_ }) +
        @(Get-ChildItem (Join-Path $DotnetUserRoot "shared"), (Join-Path $DotnetUserRoot "packs") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    foreach ($kind in $kinds) {
        Get-ChildItem $kind -Directory -Filter "$DOTNET_SDK_MAJOR.*" -ErrorAction SilentlyContinue |
            Sort-Object { [version]($_.Name -replace '-.*$') } | Select-Object -Last 1 | Remove-Item -Recurse -Force
    }
}

# An update leaves dotnet.exe as it is, because a running program may hold it, and adds the new version beside the old
function Install-dotnet-User([switch]$Update) {
    Remove-BrokenDotnet
    # Microsoft's own install script, checked for Microsoft's signature and then run as a script block, so that no
    # execution policy can stop it
    $file = Join-Path $shared.Temp "dotnet-install.ps1"
    Save-Download "https://dot.net/v1/dotnet-install.ps1" $file
    Assert-Signature $file "Microsoft Corporation"
    $installer = [scriptblock]::Create([IO.File]::ReadAllText($file))
    try {
        & $installer -Channel "$DOTNET_SDK_MAJOR.0" -InstallDir $DotnetUserRoot -NoPath -SkipNonVersionedFiles:$Update *>&1 | ForEach-Object { "$_" } | Add-Content $shared.Log -Encoding UTF8
    } catch {
        Write-LogTail
        throw
    }
    [Environment]::SetEnvironmentVariable("DOTNET_ROOT", $DotnetUserRoot, "User")
    $env:DOTNET_ROOT = $DotnetUserRoot
    Add-UserPath $DotnetUserRoot
}

function Install-node-User {
    # The official archive, checked against its published digest
    $arch = Get-Architecture
    $name = "node-v$NODE_VERSION-win-$arch"
    $archive = Join-Path $shared.Temp "$name.zip"
    Save-Download "https://nodejs.org/dist/v$NODE_VERSION/$name.zip" $archive
    $sums = (Invoke-WebRequest "https://nodejs.org/dist/v$NODE_VERSION/SHASUMS256.txt" -UseBasicParsing).Content
    $expected = ($sums -split "`n" | Where-Object { $_ -match "\s$name\.zip$" }) -replace '\s.*$', ''
    if (-not $expected -or $expected -ne (Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant()) {
        throw "The Node.js download does not match its published checksum"
    }

    # Always the same folder, so PATH stays right across Node versions. The old version keeps working until the new
    # one is unpacked, so a failed install changes nothing. A node.exe that is running moves with its folder and keeps running
    $parent = Split-Path $NodeUserRoot
    $unpacked = Join-Path $parent $name
    $previous = "$NodeUserRoot.previous"
    Remove-Item $unpacked, $previous -Recurse -Force -ErrorAction SilentlyContinue
    # Expand-Archive draws a progress bar over the installer's lines, whatever $ProgressPreference says here
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archive, $parent)
    try { Assert-Signature (Join-Path $unpacked "node.exe") "OpenJS Foundation" } catch { Remove-Item $unpacked -Recurse -Force; throw }
    if (Test-Path $NodeUserRoot) {
        Copy-GlobalPackages $NodeUserRoot $unpacked
        try {
            [IO.Directory]::Move($NodeUserRoot, $previous)
        } catch {
            Remove-Item $unpacked -Recurse -Force -ErrorAction SilentlyContinue
            throw "The Node.js in $NodeUserRoot is in use, so it cannot be replaced. Close the programs that use it, such as IKON Connect or a dev server, and run the installer again"
        }
    }
    try {
        # A virus scanner can hold the new files for a moment, and Windows then refuses the move
        Invoke-WithRetry { [IO.Directory]::Move($unpacked, $NodeUserRoot) }
    } catch {
        if (Test-Path $previous) { [IO.Directory]::Move($previous, $NodeUserRoot) }
        throw
    }
    # Windows does not delete the files of a running node.exe. The next install removes them
    Remove-Item $previous -Recurse -Force -ErrorAction SilentlyContinue
    Add-UserPath $NodeUserRoot
}

# The Node.js zip has npm keep its global packages, such as a coding agent, in the Node.js folder itself. This copies
# the ones the new folder lacks, with the files that start them
function Copy-GlobalPackages([string]$from, [string]$to) {
    Get-ChildItem -LiteralPath $from -File | Where-Object { -not (Test-Path -LiteralPath (Join-Path $to $_.Name)) } | Copy-Item -Destination $to
    $packages = Get-ChildItem -LiteralPath (Join-Path $from "node_modules") -Directory -ErrorAction SilentlyContinue |
        # A scope such as @anthropic-ai is a folder of packages
        ForEach-Object { if ($_.Name -like "@*") { Get-ChildItem -LiteralPath $_.FullName -Directory } else { $_ } }
    foreach ($package in $packages) {
        $target = $to + $package.FullName.Substring($from.Length)
        if (Test-Path -LiteralPath $target) { continue }
        # robocopy, because Copy-Item in PowerShell 5.1 fails on the long paths inside packages
        if ((Invoke-Logged robocopy.exe @($package.FullName, $target, "/E", "/R:1", "/W:1")) -ge 8) { throw "The global npm package $($package.Name) could not be copied" }
    }
}

function Install-git-User {
    # Git for Windows' own installer, which installs without an administrator when asked for this user
    # only. Run by an administrator it installs for every user anyway, into Program Files.
    $arch = if ((Get-Architecture) -eq "arm64") { "arm64" } else { "64-bit" }
    # Not from GitHub's API, which answers only 60 requests an hour from everyone behind one address
    $releases = "https://github.com/git-for-windows/git/releases"
    $tag = (Invoke-RestMethod "$releases/latest" -Headers @{ Accept = "application/json" }).tag_name
    # The installer of v2.56.1.windows.1 is named 2.56.1, and that of v2.56.1.windows.2 is named 2.56.1.2
    $name = "Git-$($tag -replace '^v' -replace '\.windows\.1$' -replace '\.windows\.', '.')-$arch.exe"
    $installer = Join-Path $shared.Temp $name
    Save-Download "$releases/download/$tag/$name" $installer
    # The person who maintains and signs Git for Windows
    Assert-Signature $installer "Johannes Schindelin"
    $process = Start-Process $installer -ArgumentList "/VERYSILENT", "/NORESTART", "/NOCANCEL", "/SP-", "/SUPPRESSMSGBOXES", "/CURRENTUSER" -Wait -PassThru
    if ($process.ExitCode -ne 0) {
        throw "The Git installer failed (exit code $($process.ExitCode))"
    }
    # The installer puts its folder on PATH itself, the user's or the machine's
    Update-SessionPath
    $userCmd = Join-Path $GitUserRoot "cmd"
    if (Test-Path $userCmd) { $shared.AddedPaths += $userCmd }
}

# --- Installing for every user ---------------------------------------------------------------------

function Install-WithWinget([string]$id) {
    $package = @{
        dotnet = @("Microsoft.DotNet.SDK.$DOTNET_SDK_MAJOR")
        node = @("OpenJS.NodeJS.LTS", "--version", $NODE_VERSION)
        git = @("Git.Git")
    }[$id]
    $code = Invoke-Quietly winget (@("install", "--id") + $package + @("-e", "--source", "winget", "--silent", "--accept-source-agreements", "--accept-package-agreements", "--disable-interactivity"))
    if ($code -ne 0) {
        throw "winget could not install $($Names[$id]) (exit code $code)"
    }
    Update-SessionPath
}

# --- The IKON tool ---------------------------------------------------------------------------------

# The running ikon processes of this install. Another user's ikon processes show no path this user can
# read, so they are left out, and they run another install anyway. This uses Get-Process because a
# standard user's SSH session may not be allowed to query Win32_Process
function Get-RunningIkon {
    $exe = Join-Path $DotnetToolsDir "ikon.exe"
    # The comma keeps a single process in an array, because PowerShell 5.1 would unroll it otherwise
    return ,@(Get-Process ikon -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe })
}

# Windows cannot replace an ikon.exe that is running. So, as 'ikon self update' does, this writes the
# tool's maintenance marker, which keeps new ikon processes from starting while the tool is replaced,
# and asks the running ones to exit. IKON Connect exits, and IKON Desktop or the logon task starts it
# again once the marker is gone (ToolMaintenance.cs). Clear-IkonExitRequest undoes this, also after
# Ctrl+C during the wait.
function Request-IkonExit {
    if ((Get-RunningIkon).Count -eq 0) { return }
    $dataFolder = Get-IkonDataFolder
    if (-not $dataFolder) { return }
    $toolFolder = Join-Path $dataFolder "tool"
    $shared.MaintenanceMarker = Join-Path $toolFolder ".maintenance"
    # The script's own ikon runs are part of the maintenance and must not wait for it
    $shared.OwnsMaintenanceVariable = -not $env:IKON_MAINTENANCE_OWNER
    $env:IKON_MAINTENANCE_OWNER = "1"
    try {
        $null = New-Item -ItemType Directory -Force -Path $toolFolder
        [IO.File]::WriteAllText($shared.MaintenanceMarker, '{"reason":"updated"}')
        [IO.File]::WriteAllText((Join-Path $toolFolder ".restart-requested"), [DateTime]::UtcNow.Ticks.ToString())
    } catch {
        # The update still runs. It fails only if an ikon process keeps running, and the install then reports tool-in-use
        Clear-IkonExitRequest
        return
    }
    Say "Waiting for the running ikon processes to exit"
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-RunningIkon).Count -gt 0 -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
}

function Clear-IkonExitRequest {
    if (-not $shared.MaintenanceMarker) { return }
    Remove-Item -LiteralPath $shared.MaintenanceMarker -ErrorAction SilentlyContinue
    if ($shared.OwnsMaintenanceVariable) { Remove-Item Env:IKON_MAINTENANCE_OWNER -ErrorAction SilentlyContinue }
    $shared.MaintenanceMarker = $null
}

function Install-IkonTool {
    # Uses a config file of its own, because a global tool install also reads NuGet settings from the current folder
    $config = Join-Path $shared.Temp "NuGet.Config"
    Set-Content $config -Encoding UTF8 -Value @'
<?xml version="1.0" encoding="utf-8"?>
<configuration>
  <packageSources>
    <clear />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
</configuration>
'@
    $common = @("ikon", "--global", "--no-http-cache", "--configfile", $config)

    try {
        Request-IkonExit

        # Update what is there, install what is not, and replace an install too broken for either, or one whose
        # ikon.exe is gone. A dev channel build (ikon-dev) also provides the 'ikon' command, so it is removed too,
        # because this installs the released tool. While an ikon process is still running, the update and install fail
        # only because Windows locks its files, and uninstalling then would remove part of a working tool
        $command = Join-Path $DotnetToolsDir "ikon.exe"
        if (((Invoke-Logged dotnet (@("tool", "update") + $common)) -ne 0 -and
            (Invoke-Logged dotnet (@("tool", "install") + $common)) -ne 0) -or -not (Test-Path $command)) {
            $inUse = (Get-RunningIkon).Count -gt 0
            if (-not $inUse) {
                $null = Invoke-Logged dotnet @("tool", "uninstall", "ikon", "--global")
                $null = Invoke-Logged dotnet @("tool", "uninstall", "ikon-dev", "--global")
                # An ikon.exe that no installed tool owns would keep the new one from being written
                Remove-Item $command -ErrorAction SilentlyContinue
            }
            if ($inUse -or (Invoke-Logged dotnet (@("tool", "install") + $common)) -ne 0) {
                Write-LogTail
                if (-not $inUse -and -not (Get-Process ikon -ErrorAction SilentlyContinue)) { throw "The IKON tool could not be installed" }
                $failure = [Exception]::new("The IKON tool could not be installed. Close IKON Connect and any other ikon program that is running, then run the installer again")
                $failure.Data["code"] = "tool-in-use"
                throw $failure
            }
        }
    } finally {
        Clear-IkonExitRequest
    }

    Add-UserPath $DotnetToolsDir
    Add-UserPath (Join-Path $env:USERPROFILE ".local\share\ikon\bin")
    if (-not (Get-ToolVersion ikon)) {
        throw "The IKON tool was installed but does not run"
    }
    # With Git here already, this only lets plain git reach an app's ikon:// origin
    if ((Get-ToolVersion git) -and (Invoke-Ikon @("install", "git")) -ne 0) {
        Step ikon "warning" "Git commands cannot reach an app's ikon:// origin. Run 'ikon install git' to try again"
    }
}

# --- Run ---------------------------------------------------------------------------------------------

# When the script runs as a file, it reports through the exit code. Under iex this code runs in the caller's scope,
# where exit would close their window or end their script, so it only sets $LASTEXITCODE.
$runAsFile = $installerCommand.CommandType -eq "ExternalScript" -and $installerCommand.ScriptContents -match "function Install-Ikon"

# Administrators turn on Constrained Language Mode together with rules about which programs may run.
# The installer calls .NET directly, which that mode refuses with an error that names neither cause,
# so the check comes first and uses nothing the mode forbids: no Say or Emit, which call .NET, and
# no output inside a function, whose result the caller would capture
if ($ExecutionContext.SessionState.LanguageMode -ne "FullLanguage") {
    if ($args -contains "json" -or $args -contains "--format=json") {
        @{ event = "result"; ok = $false; code = "restricted"; message = $RestrictedMessage } | ConvertTo-Json -Compress
    } else {
        Write-Host ""
        Write-Host $RestrictedMessage -ForegroundColor Yellow
    }
    $exitCode = 1
} else {
    $exitCode = Install-Ikon @args
}

if ($runAsFile) {
    exit $exitCode
}
$global:LASTEXITCODE = $exitCode
} $MyInvocation.MyCommand @args
