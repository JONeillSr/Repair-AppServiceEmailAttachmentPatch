<#
.SYNOPSIS
    Checks and re-applies the App Service Email plugin attachment path patch
    on Azure App Service WordPress containers.

.DESCRIPTION
    The Microsoft App Service Email plugin v1.2.1 (and earlier) contains a bug
    where WooCommerce email attachments fail with "ContentBytes invalid. Should
    be base64" because the plugin uses ABSPATH to resolve attachment paths,
    which points to the wrong directory on Azure App Service containers.

    This script connects to your Azure App Service via the Kudu REST API,
    inspects the plugin file, and re-applies the patch if it has been
    overwritten by a plugin update.

    Safe to run repeatedly — it detects whether the patch is already applied
    and skips if no action is needed.

    Run this script after any App Service Email plugin update, or schedule it
    as part of your regular maintenance routine.

.PARAMETER SiteName
    The Azure App Service site name (e.g. 'jtcustomtrailers' for
    jtcustomtrailers.azurewebsites.net).

.PARAMETER ResourceGroup
    The Azure Resource Group containing the App Service.

.PARAMETER SubscriptionId
    Your Azure Subscription ID. If omitted, uses the current az CLI default.

.PARAMETER PluginPath
    Path to the controller file inside the container.
    Defaults to the known path for containerized WordPress on Azure App Service.

.PARAMETER WhatIf
    Shows what would be changed without making any modifications.

.EXAMPLE
    .\Repair-AppServiceEmailAttachmentPatch.ps1 -SiteName "jtcustomtrailers" -ResourceGroup "JTCustomTrailers-RG"

.EXAMPLE
    .\Repair-AppServiceEmailAttachmentPatch.ps1 -SiteName "jtcustomtrailers" -ResourceGroup "JTCustomTrailers-RG" -WhatIf

.NOTES
    Author:         John O'Neill Sr.
    Company:        Azure Innovators
    Create Date:    06/01/2026
    Version:        1.0.0
    Change Date:
    Change Purpose:

.CHANGELOG
    1.0.0 - 06/01/2026 - Initial release. Detects and re-applies the
                         App Service Email plugin attachment path fix via
                         Kudu REST API using az CLI credentials.

.LINK
    https://github.com/Azure/Wordpress-on-Linux-App-Service-plugins
    https://github.com/JONeillSr/Shipping-Management
#>

[CmdletBinding(SupportsShouldProcess)]
param (
    [Parameter(Mandatory = $true, HelpMessage = 'Azure App Service site name')]
    [ValidateNotNullOrEmpty()]
    [string]$SiteName,

    [Parameter(Mandatory = $true, HelpMessage = 'Azure Resource Group name')]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroup,

    [Parameter(Mandatory = $false, HelpMessage = 'Azure Subscription ID (uses az CLI default if omitted)')]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $false, HelpMessage = 'Path to the controller file inside the container')]
    [string]$PluginPath = '/var/www/wordpress/wp-content/plugins/app_service_email/admin/mailer/class-azure_app_service_email-controller.php'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

#region ── Constants ──────────────────────────────────────────────────────────

$SCRIPT_VERSION   = '1.0.0'
$PATCH_MARKER     = 'WP_CONTENT_DIR'   # String only present after patch is applied
$BACKUP_SUFFIX    = '.bak'

# The original buggy block (as it appears in plugin v1.2.1)
$ORIGINAL_BLOCK = @'
        foreach ($filePaths as $path) {
            if ($path[0] !== '/') {
                $path = ABSPATH . trim($path);
            }
'@

# The patched replacement block
$PATCHED_BLOCK = @'
        foreach ($filePaths as $path) {
            $path = trim($path);
            if (empty($path)) { continue; }
            if ($path[0] !== '/') {
                $wp_root = rtrim(str_replace('wp-content', '', WP_CONTENT_DIR), '/');
                $path = $wp_root . '/' . $path;
            }
'@

#endregion

#region ── Logging ────────────────────────────────────────────────────────────

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'SUCCESS', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $prefix = switch ($Level) {
        'INFO'    { '[INFO   ]' }
        'SUCCESS' { '[SUCCESS]' }
        'WARN'    { '[WARN   ]' }
        'ERROR'   { '[ERROR  ]' }
    }
    $color = switch ($Level) {
        'INFO'    { 'Cyan' }
        'SUCCESS' { 'Green' }
        'WARN'    { 'Yellow' }
        'ERROR'   { 'Red' }
    }
    Write-Host "$timestamp $prefix $Message" -ForegroundColor $color
}

#endregion

#region ── Prerequisites ──────────────────────────────────────────────────────

function Test-Prerequisites {
    Write-Log 'Checking prerequisites...'

    # az CLI
    if (-not (Get-Command 'az' -ErrorAction SilentlyContinue)) {
        Write-Log 'Azure CLI (az) is not installed. Install via: winget install Microsoft.AzureCLI' -Level ERROR
        throw 'Missing prerequisite: Azure CLI'
    }

    # Logged in
    $account = az account show 2>$null | ConvertFrom-Json
    if (-not $account) {
        Write-Log 'Not logged in to Azure CLI. Run: az login' -Level ERROR
        throw 'Not authenticated to Azure CLI'
    }

    Write-Log "Authenticated as: $($account.user.name)" -Level SUCCESS

    # Set subscription if provided
    if ($SubscriptionId) {
        az account set --subscription $SubscriptionId | Out-Null
        Write-Log "Subscription set to: $SubscriptionId"
    }
    else {
        Write-Log "Using default subscription: $($account.id)"
    }
}

#endregion

#region ── Kudu API ───────────────────────────────────────────────────────────

function Get-KuduCredentials {
    Write-Log "Retrieving Kudu publishing credentials for: $SiteName"

    $creds = az webapp deployment list-publishing-credentials `
        --name $SiteName `
        --resource-group $ResourceGroup `
        --query '{user:publishingUserName, pass:publishingPassword}' `
        --output json 2>$null | ConvertFrom-Json

    if (-not $creds) {
        Write-Log 'Failed to retrieve publishing credentials. Check site name and resource group.' -Level ERROR
        throw 'Unable to get Kudu credentials'
    }

    return $creds
}

function Invoke-KuduCommand {
    param(
        [string]$Command,
        [PSCustomObject]$Credentials
    )

    $kuduUrl  = "https://$SiteName.scm.azurewebsites.net/api/command"
    $authPair = "$($Credentials.user):$($Credentials.pass)"
    $authB64  = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($authPair))

    $body = @{ command = $Command; dir = '/' } | ConvertTo-Json

    $response = Invoke-RestMethod `
        -Uri $kuduUrl `
        -Method POST `
        -Headers @{ Authorization = "Basic $authB64" } `
        -ContentType 'application/json' `
        -Body $body

    return $response
}

#endregion

#region ── Patch Logic ────────────────────────────────────────────────────────

function Get-PatchStatus {
    param([PSCustomObject]$Credentials)

    Write-Log "Reading plugin file from container: $PluginPath"

    $escapedPath = $PluginPath -replace "'", "'\''"
    $result = Invoke-KuduCommand -Command "cat '$escapedPath'" -Credentials $Credentials

    if ([string]::IsNullOrWhiteSpace($result.Output)) {
        Write-Log 'Plugin file not found or empty. Verify the PluginPath parameter.' -Level ERROR
        throw 'Plugin file not readable via Kudu'
    }

    $content = $result.Output

    $status = [PSCustomObject]@{
        Content        = $content
        IsPatched      = $content.Contains($PATCH_MARKER)
        HasOriginal    = $content.Contains($ORIGINAL_BLOCK.Trim())
        PluginVersion  = if ($content -match "version.*?'([0-9.]+)'") { $Matches[1] } else { 'unknown' }
    }

    return $status
}

function Invoke-Patch {
    param(
        [PSCustomObject]$Credentials,
        [string]$CurrentContent
    )

    # Build Python patch command — avoids shell escaping nightmares
    $pythonScript = @"
import sys
path = '$($PluginPath -replace "'", "\\'")'
with open(path, 'r') as f:
    content = f.read()

# Backup
with open(path + '$BACKUP_SUFFIX', 'w') as f:
    f.write(content)

old = '''$($ORIGINAL_BLOCK.TrimEnd())'''
new = '''$($PATCHED_BLOCK.TrimEnd())'''

if old in content:
    content = content.replace(old, new)
    with open(path, 'w') as f:
        f.write(content)
    print('PATCHED')
elif '$PATCH_MARKER' in content:
    print('ALREADY_PATCHED')
else:
    print('NOT_FOUND')
    sys.exit(1)
"@

    # Write the Python script to a temp file on the container, then execute it
    $escapedScript = $pythonScript -replace '"', '\"'
    $writeCmd = "python3 -c `"$escapedScript`""

    $result = Invoke-KuduCommand -Command $writeCmd -Credentials $Credentials
    return $result.Output.Trim()
}

#endregion

#region ── Main ───────────────────────────────────────────────────────────────

function Main {
    Write-Host ''
    Write-Host '═══════════════════════════════════════════════════════════════' -ForegroundColor DarkCyan
    Write-Host "  App Service Email Attachment Patch  v$SCRIPT_VERSION" -ForegroundColor Cyan
    Write-Host '  Azure Innovators — JT Custom Trailers' -ForegroundColor Cyan
    Write-Host '═══════════════════════════════════════════════════════════════' -ForegroundColor DarkCyan
    Write-Host ''

    Test-Prerequisites

    $creds = Get-KuduCredentials

    $status = Get-PatchStatus -Credentials $creds

    Write-Log "Plugin version detected: $($status.PluginVersion)"

    if ($status.IsPatched) {
        Write-Log 'Patch is already applied — no action needed.' -Level SUCCESS
        Write-Host ''
        Write-Host '  Result: ' -NoNewline
        Write-Host 'UP TO DATE ✓' -ForegroundColor Green
        Write-Host ''
        return
    }

    if (-not $status.HasOriginal) {
        Write-Log 'Original buggy block not found. The plugin may have changed significantly.' -Level WARN
        Write-Log 'Manual inspection recommended. Patch NOT applied.' -Level WARN
        Write-Log "File path: $PluginPath" -Level WARN
        return
    }

    Write-Log 'Patch NOT applied — original buggy code detected.' -Level WARN
    Write-Log 'Backup will be written to: ' + $PluginPath + $BACKUP_SUFFIX

    if ($PSCmdlet.ShouldProcess($PluginPath, 'Apply attachment path patch')) {
        Write-Log 'Applying patch...'
        $patchResult = Invoke-Patch -Credentials $creds -CurrentContent $status.Content

        switch ($patchResult) {
            'PATCHED' {
                Write-Log 'Patch applied successfully!' -Level SUCCESS

                # Verify
                Write-Log 'Verifying patch...'
                $verify = Get-PatchStatus -Credentials $creds
                if ($verify.IsPatched) {
                    Write-Log 'Verification passed — patch confirmed in live file.' -Level SUCCESS
                }
                else {
                    Write-Log 'Verification FAILED — patch may not have saved correctly. Check the file manually.' -Level ERROR
                }
            }
            'ALREADY_PATCHED' {
                Write-Log 'File was already patched (detected during apply). No changes made.' -Level SUCCESS
            }
            'NOT_FOUND' {
                Write-Log 'Patch target block not found during apply. Plugin structure may have changed.' -Level ERROR
                Write-Log 'Manual inspection required.' -Level ERROR
            }
            default {
                Write-Log "Unexpected result from patch script: $patchResult" -Level ERROR
            }
        }
    }
    else {
        Write-Log 'WhatIf mode — no changes made. Would have patched:' -Level WARN
        Write-Log $PluginPath -Level WARN
    }

    Write-Host ''
    Write-Host '═══════════════════════════════════════════════════════════════' -ForegroundColor DarkCyan
    Write-Host ''
}

Main

#endregion
