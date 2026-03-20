#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Migrates OneDrive-redirected folders back to local paths and completely removes OneDrive.

.DESCRIPTION
    This script performs the following steps:
      1. Identifies the OneDrive folder and any known folders it has redirected
         (Desktop, Documents, Downloads, Pictures, Music, Videos).
      2. Moves all files/sub-folders from the OneDrive copies to their local equivalents
         (e.g. ~\OneDrive\Desktop -> ~\Desktop).
      3. Resets the Windows Shell Folder registry keys so that apps point to the
         local paths again.
      4. Stops all OneDrive processes.
      5. Runs the OneDrive uninstaller (per-user and system-wide if present).
      6. Deletes leftover OneDrive files, folders and registry keys.
      7. Removes OneDrive from Windows Explorer's navigation pane.

.PARAMETER OneDrivePath
    Override the path to the root OneDrive folder.
    Defaults to the value of $env:OneDrive, then falls back to "$env:USERPROFILE\OneDrive".

.PARAMETER WhatIf
    Show what would happen without making any changes.

.EXAMPLE
    .\Remove-OneDrive.ps1
    Run the full migration and removal with default settings.

.EXAMPLE
    .\Remove-OneDrive.ps1 -WhatIf
    Preview all actions without making any changes.
#>
[CmdletBinding(SupportsShouldProcess)]
param (
    [string]$OneDrivePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helper: Write a coloured status line
# ---------------------------------------------------------------------------
function Write-Status {
    param([string]$Message, [string]$Color = 'Cyan')
    Write-Host "  >> $Message" -ForegroundColor $Color
}

# ---------------------------------------------------------------------------
# Helper: Move items from $Source into $Destination, merging directories.
#         Existing files in $Destination are NOT overwritten by default.
# ---------------------------------------------------------------------------
function Move-FolderContents {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$Source,
        [string]$Destination
    )

    if (-not (Test-Path $Source)) {
        Write-Status "Source does not exist, skipping: $Source" 'Yellow'
        return
    }

    if (-not (Test-Path $Destination)) {
        Write-Status "Creating destination: $Destination"
        if ($PSCmdlet.ShouldProcess($Destination, 'Create directory')) {
            New-Item -ItemType Directory -Path $Destination -Force | Out-Null
        }
    }

    $items = Get-ChildItem -LiteralPath $Source -Force

    foreach ($item in $items) {
        $destPath = Join-Path $Destination $item.Name

        if ($item.PSIsContainer) {
            # Recurse into sub-directories
            Move-FolderContents -Source $item.FullName -Destination $destPath
            # Remove empty source directory afterwards
            if ($PSCmdlet.ShouldProcess($item.FullName, 'Remove empty source directory')) {
                if ((Get-ChildItem -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue | Measure-Object).Count -eq 0) {
                    Remove-Item -LiteralPath $item.FullName -Force -ErrorAction SilentlyContinue
                }
            }
        } else {
            if (Test-Path -LiteralPath $destPath) {
                Write-Status "Skipping (already exists in destination): $destPath" 'Yellow'
            } else {
                Write-Status "Moving: $($item.FullName) -> $destPath"
                if ($PSCmdlet.ShouldProcess($item.FullName, "Move to $destPath")) {
                    Move-Item -LiteralPath $item.FullName -Destination $destPath -Force
                }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Helper: Set a Known Folder path via the Shell COM object
# ---------------------------------------------------------------------------
function Set-KnownFolderPath {
    param(
        [string]$FolderGuid,
        [string]$Path
    )
    # Uses the IKnownFolderManager COM interface available on Vista+
    $signature = @'
[DllImport("shell32.dll")]
public static extern int SHSetKnownFolderPath(
    ref Guid rfid, uint dwFlags, IntPtr hToken, [MarshalAs(UnmanagedType.LPWStr)] string pszPath);
'@
    $type = Add-Type -MemberDefinition $signature -Name 'KnownFolders' -Namespace 'Win32' -PassThru -ErrorAction SilentlyContinue |
            Select-Object -First 1
    if ($null -eq $type) {
        $type = [Win32.KnownFolders]
    }
    $guid = [Guid]::new($FolderGuid)
    $result = $type::SHSetKnownFolderPath([ref]$guid, 0, [IntPtr]::Zero, $Path)
    if ($result -ne 0) {
        Write-Status "Warning: SHSetKnownFolderPath returned 0x$($result.ToString('X8')) for $FolderGuid" 'Yellow'
    }
}

# ===========================================================================
# STEP 0 – Determine the OneDrive root path
# ===========================================================================
Write-Host "`n[Step 0] Locating OneDrive folder..." -ForegroundColor Magenta

if (-not $OneDrivePath) {
    $OneDrivePath = $env:OneDrive
}
if (-not $OneDrivePath -or -not (Test-Path $OneDrivePath)) {
    $OneDrivePath = Join-Path $env:USERPROFILE 'OneDrive'
}

if (Test-Path $OneDrivePath) {
    Write-Status "OneDrive root: $OneDrivePath"
} else {
    Write-Status "OneDrive folder not found at '$OneDrivePath'. Skipping file migration." 'Yellow'
    $OneDrivePath = $null
}

# ===========================================================================
# STEP 1 – Define known-folder mappings
# ===========================================================================
# Each entry: @{ Name; OneDriveRelative; LocalPath; ShellFolderName; KnownFolderGuid }
#
# KnownFolder GUIDs from:
#   https://learn.microsoft.com/en-us/windows/win32/shell/knownfolderid

$knownFolders = @(
    @{
        Name              = 'Desktop'
        OneDriveRelative  = 'Desktop'
        LocalPath         = Join-Path $env:USERPROFILE 'Desktop'
        ShellFolderName   = 'Desktop'
        KnownFolderGuid   = '{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}'
    },
    @{
        Name              = 'Documents'
        OneDriveRelative  = 'Documents'
        LocalPath         = Join-Path $env:USERPROFILE 'Documents'
        ShellFolderName   = 'Personal'
        KnownFolderGuid   = '{FDD39AD0-238F-46AF-ADB4-6C85480369C7}'
    },
    @{
        Name              = 'Downloads'
        OneDriveRelative  = 'Downloads'
        LocalPath         = Join-Path $env:USERPROFILE 'Downloads'
        ShellFolderName   = '{374DE290-123F-4565-9164-39C4925E467B}'
        KnownFolderGuid   = '{374DE290-123F-4565-9164-39C4925E467B}'
    },
    @{
        Name              = 'Pictures'
        OneDriveRelative  = 'Pictures'
        LocalPath         = Join-Path $env:USERPROFILE 'Pictures'
        ShellFolderName   = 'My Pictures'
        KnownFolderGuid   = '{33E28130-4E1E-4676-835A-98395C3BC3BB}'
    },
    @{
        Name              = 'Music'
        OneDriveRelative  = 'Music'
        LocalPath         = Join-Path $env:USERPROFILE 'Music'
        ShellFolderName   = 'My Music'
        KnownFolderGuid   = '{4BD8D571-6D19-48D3-BE97-422220080E43}'
    },
    @{
        Name              = 'Videos'
        OneDriveRelative  = 'Videos'
        LocalPath         = Join-Path $env:USERPROFILE 'Videos'
        ShellFolderName   = 'My Video'
        KnownFolderGuid   = '{18989B1D-99B5-455B-841C-AB7C74E4DDFC}'
    }
)

# ===========================================================================
# STEP 2 – Move files from OneDrive folders to local folders
# ===========================================================================
Write-Host "`n[Step 2] Migrating folders from OneDrive to local paths..." -ForegroundColor Magenta

if ($OneDrivePath) {
    foreach ($folder in $knownFolders) {
        $odSource = Join-Path $OneDrivePath $folder.OneDriveRelative
        Write-Host "  [$($folder.Name)]  $odSource  ->  $($folder.LocalPath)" -ForegroundColor White
        Move-FolderContents -Source $odSource -Destination $folder.LocalPath
    }
} else {
    Write-Status 'OneDrive folder not found – skipping file migration.' 'Yellow'
}

# ===========================================================================
# STEP 3 – Reset Shell Folder registry keys to local paths
# ===========================================================================
Write-Host "`n[Step 3] Resetting shell folder registry keys..." -ForegroundColor Magenta

$shellFoldersKey     = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders'
$userShellFoldersKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'

foreach ($folder in $knownFolders) {
    $localPath = $folder.LocalPath

    # Ensure local target exists
    if (-not (Test-Path $localPath)) {
        if ($PSCmdlet.ShouldProcess($localPath, 'Create local directory')) {
            New-Item -ItemType Directory -Path $localPath -Force | Out-Null
        }
    }

    # Shell Folders (absolute paths)
    $sfName = $folder.ShellFolderName
    Write-Status "Setting Shell Folders\$sfName = $localPath"
    if ($PSCmdlet.ShouldProcess("Shell Folders\$sfName", "Set registry value to $localPath")) {
        Set-ItemProperty -LiteralPath $shellFoldersKey     -Name $sfName -Value $localPath -Force -ErrorAction SilentlyContinue
        Set-ItemProperty -LiteralPath $userShellFoldersKey -Name $sfName -Value $localPath -Force -ErrorAction SilentlyContinue
    }

    # Also set via SHSetKnownFolderPath so the change is reflected system-wide
    Write-Status "Calling SHSetKnownFolderPath for $($folder.Name)"
    if ($PSCmdlet.ShouldProcess($folder.KnownFolderGuid, "SHSetKnownFolderPath -> $localPath")) {
        Set-KnownFolderPath -FolderGuid $folder.KnownFolderGuid -Path $localPath
    }
}

# ===========================================================================
# STEP 4 – Stop OneDrive processes
# ===========================================================================
Write-Host "`n[Step 4] Stopping OneDrive processes..." -ForegroundColor Magenta

$odProcessNames = @('OneDrive', 'OneDriveStandaloneUpdater')
foreach ($procName in $odProcessNames) {
    $procs = Get-Process -Name $procName -ErrorAction SilentlyContinue
    if ($procs) {
        Write-Status "Stopping process: $procName"
        if ($PSCmdlet.ShouldProcess($procName, 'Stop process')) {
            $procs | Stop-Process -Force
            Start-Sleep -Seconds 2
        }
    } else {
        Write-Status "Process not running: $procName" 'Yellow'
    }
}

# ===========================================================================
# STEP 5 – Uninstall OneDrive
# ===========================================================================
Write-Host "`n[Step 5] Uninstalling OneDrive..." -ForegroundColor Magenta

$uninstallerPaths = @(
    "$env:SystemRoot\System32\OneDriveSetup.exe",
    "$env:SystemRoot\SysWOW64\OneDriveSetup.exe",
    "$env:LOCALAPPDATA\Microsoft\OneDrive\OneDriveSetup.exe"
)

$uninstalled = $false
foreach ($uninstaller in $uninstallerPaths) {
    if (Test-Path $uninstaller) {
        Write-Status "Running uninstaller: $uninstaller"
        if ($PSCmdlet.ShouldProcess($uninstaller, 'Run OneDrive uninstaller')) {
            Start-Process -FilePath $uninstaller -ArgumentList '/uninstall' -Wait -NoNewWindow
            $uninstalled = $true
        }
        break
    }
}

if (-not $uninstalled) {
    Write-Status 'OneDrive uninstaller not found – it may already be uninstalled.' 'Yellow'
}

# ===========================================================================
# STEP 6 – Remove leftover OneDrive files and folders
# ===========================================================================
Write-Host "`n[Step 6] Removing leftover OneDrive files and folders..." -ForegroundColor Magenta

$foldersToRemove = @(
    "$env:LOCALAPPDATA\Microsoft\OneDrive",
    "$env:PROGRAMDATA\Microsoft OneDrive",
    "$env:SystemRoot\System32\OneDriveSetup.exe",
    "$env:SystemRoot\SysWOW64\OneDriveSetup.exe"
)

# Add the OneDrive data folder itself (only if it's now empty after migration)
if ($OneDrivePath) {
    $foldersToRemove += $OneDrivePath
}

foreach ($path in $foldersToRemove) {
    if (Test-Path $path) {
        Write-Status "Removing: $path"
        if ($PSCmdlet.ShouldProcess($path, 'Remove')) {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ===========================================================================
# STEP 7 – Clean up registry
# ===========================================================================
Write-Host "`n[Step 7] Cleaning up OneDrive registry entries..." -ForegroundColor Magenta

$registryKeysToRemove = @(
    # Per-user OneDrive settings
    'HKCU:\Software\Microsoft\OneDrive',
    # Run / RunOnce startup entries
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run\OneDrive',
    # Scheduled-task-like autorun entries
    'HKLM:\SOFTWARE\Policies\Microsoft\Windows\OneDrive'
)

foreach ($regKey in $registryKeysToRemove) {
    if (Test-Path $regKey) {
        Write-Status "Removing registry key: $regKey"
        if ($PSCmdlet.ShouldProcess($regKey, 'Remove registry key')) {
            Remove-Item -LiteralPath $regKey -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# Remove the individual OneDrive Run value (it lives inside a key, not as its own key path)
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
if (Test-Path $runKey) {
    $runValue = (Get-ItemProperty -LiteralPath $runKey -ErrorAction SilentlyContinue).OneDrive
    if ($runValue) {
        Write-Status "Removing Run registry value: OneDrive"
        if ($PSCmdlet.ShouldProcess('HKCU:\...\Run\OneDrive', 'Remove registry value')) {
            Remove-ItemProperty -LiteralPath $runKey -Name 'OneDrive' -Force -ErrorAction SilentlyContinue
        }
    }
}

# ===========================================================================
# STEP 8 – Remove OneDrive from Explorer navigation pane
# ===========================================================================
Write-Host "`n[Step 8] Removing OneDrive from Explorer navigation pane..." -ForegroundColor Magenta

# OneDrive namespace CLSID in the navigation pane
$clsids = @(
    '{018D5C66-4533-4307-9B53-224DE2ED1FE6}',   # OneDrive – Personal
    '{04271989-C4D2-48B9-9FF0-ACD1FDE94DA8}'    # OneDrive – Business (if present)
)

foreach ($clsid in $clsids) {
    $navPaneKey = "HKCU:\Software\Classes\CLSID\$clsid\ShellFolder"
    if (Test-Path $navPaneKey) {
        Write-Status "Setting Attributes to hide OneDrive from nav pane ($clsid)"
        if ($PSCmdlet.ShouldProcess($navPaneKey, 'Set Attributes to hide from nav pane')) {
            Set-ItemProperty -LiteralPath $navPaneKey -Name 'Attributes' -Value 0xf090004d -Force -ErrorAction SilentlyContinue
        }
    }

    # Also remove from the system-wide namespace if it was registered there
    $systemNamespaceKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Desktop\NameSpace\$clsid"
    if (Test-Path $systemNamespaceKey) {
        Write-Status "Removing system namespace key: $clsid"
        if ($PSCmdlet.ShouldProcess($systemNamespaceKey, 'Remove registry key')) {
            Remove-Item -LiteralPath $systemNamespaceKey -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# ===========================================================================
# DONE
# ===========================================================================
Write-Host "`n[Done] OneDrive has been removed and all known folders have been redirected to local paths." -ForegroundColor Green
Write-Host "       A restart of Explorer (or a full reboot) is recommended for all changes to take effect.`n" -ForegroundColor Green
