# Links addons\OneMoreQuest into WoW Forever's AddOns folder using a Windows Junction (no admin required)
# so git pull + /reload is all you need.
param(
    [string]$Game = "${env:ProgramFiles(x86)}\World of Warcraft\_forever_"
)
$ErrorActionPreference = "Stop"

$addons = Join-Path $Game "Interface\AddOns"
if (-not (Test-Path $addons)) {
    throw "Can't find $addons. Use -Game to say where WoW Forever is installed."
}

$repo = (Resolve-Path (Split-Path $PSScriptRoot)).Path
$src = (Resolve-Path (Join-Path $repo "addons\OneMoreQuest")).Path
$dst = Join-Path $addons "OneMoreQuest"

if (Test-Path -LiteralPath $dst) {
    $item = Get-Item -LiteralPath $dst -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        $target = ($item.Target | Select-Object -First 1)
        if ($target -and ((Resolve-Path $target -ErrorAction SilentlyContinue).Path -eq $src)) {
            "Already linked: $dst -> $src"
            return
        }
        [IO.Directory]::Delete($dst)
    } else {
        if (Test-Path -LiteralPath (Join-Path $dst ".git")) {
            throw "Refusing to remove $dst because it contains a .git folder."
        }
        Remove-Item -LiteralPath $dst -Recurse -Force
    }
}

New-Item -ItemType Junction -Path $dst -Target $src | Out-Null
"Linked $dst -> $src"
"Remove or ignore OneMoreQuest in the CurseForge app on this machine so it won't overwrite your repo."
"Restart WoW if it was already running; after that, git pull + /reload picks up Lua changes."
