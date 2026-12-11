# Copyright (c) 2026 GitOps Manager, S.L.
# SPDX-License-Identifier: Apache-2.0
<#
.SYNOPSIS
    One-shot setup for the AKS Manager bootstrap: phase 1, Let's Encrypt.

.DESCRIPTION
    Run once per client, from the root of your PRIVATE copy of
    aksmanager-bootstrap, signed in with `az login --tenant <tenant>` as an
    account that is Owner on the shared services subscription.

    Phase 1 stands up the certificate pipeline: everything it needs, and the
    Container Apps job that issues and renews the certificates. In order:

      1. Preflight: tools, tenant, subscription, your rights, hosted-zones.json.
      2. Resource providers registered (idempotent).
      3. The shared services resource group.
      4. Terraform state: storage account aksmanagertf<12 hex of subscription>,
         container tfstate, Entra ID access only (shared keys off).
      5. The Key Vault -- created if missing (RBAC, soft delete, purge
         protection); an existing one is used as is.
      6. The container registry, when CONTAINER_REGISTRY_NAME is set -- created
         if missing.
      7. The certificate job's managed identity, id-aksmanager-letsencrypt, and
         its roles: Key Vault Secrets Officer on the vault, Storage Blob Data
         Contributor on the state container, and the customer's DNS-01 role on
         every public zone in hosted-zones.json. You get Secrets Officer and
         blob access too, for this first run.
      8. The vault guard: a zone whose <prefix>-dns-zone-certs is a manually
         saved certificate (not managed_by=Terraform), live or soft-deleted, is
         left out of this run and reported. Manual certificates are never
         overwritten.
      9. The bootstrap GitHub App's credentials, read from the Key Vault
         (global-bootstrap-github-app): the org and repo the workflow runs in.
     10. A Log Analytics workspace and a Container Apps environment for the job.
     11. The certificate job, job-aksmanager-letsencrypt: image
         mcr.microsoft.com/azure-cli, running scripts/lets-encrypt-job.sh as
         id-aksmanager-letsencrypt, weekly on its own cron. It is the Azure
         counterpart of the AWS eksmanager-lets-encrypt CodeBuild project.
     12. The workflow's identity, id-aksmanager-github: a federated credential
         for this repo's main branch, allowed only to start that job and read
         its logs (custom role AKSManagerJobStarter + Log Analytics Reader).
     13. pinned.auto.tfvars.json written to your private repo. Settings ->
         Terraform -> Reload reads it, and so does the workflow.

    Certificates are not issued here. Run the "Run lets encrypt certificate
    job" workflow (.github/workflows/lets-encrypt.yml) afterwards, or wait for
    the weekly schedule. Issuance always runs inside Azure as the job's
    identity, never under the operator's login or from the operator's network.

    It never creates DNS zones or delegation: those are yours, listed in
    hosted-zones.json. The agent bootstrap is a later phase.

    Idempotent -- safe to re-run.

.NOTES
    PREREQUISITES
      - PowerShell 7.1 or later (pwsh). RSA.ImportFromPem, used to sign the
        GitHub App JWT, needs .NET 5.
      - az CLI, signed in: az login --tenant <AZURE_TENANT_ID>
      - hosted-zones.json in the repo root (copy example-hosted-zones.json)
      - Owner or User Access Administrator on every subscription holding a
        zone in hosted-zones.json: this creates the TXT-only DNS-01 role
        AKSManagerCertManager there if it is missing (or set CERT_DNS_ROLE to
        use a role of your own, e.g. "DNS Zone Contributor").

.EXAMPLE
    Paste the PowerShell block from Settings -> Terraform (Azure), then:

    .\setup-pipeline.ps1

    A private registry (no public endpoint) needs Premium; the default is Basic:

    .\setup-pipeline.ps1 -ContainerRegistrySku Premium

    Optional overrides:
      $env:CERT_DNS_ROLE = "DNS Zone Contributor"     # default: AKSManagerCertManager, created if missing
      $env:AKSMANAGER_ALLOW_EMPTY_STATE = "true"      # see the empty-state guard

    OPT-IN FEATURES -- all off unless set. Off, this script does exactly what it
    did before these features existed. Test each in a demo subscription first.
      $env:ZONE_GRANTS = "1"       # step 12: the Let's Encrypt workflow may give the
                                   # certificate job its DNS-01 role on a zone added later
      $env:CREATE_CLUSTER = "1"    # step 12b: the cluster identities / create-cluster
                                   # identity, its custom roles and state container
      $env:AKS_SUBSCRIPTIONS = "<id>,<id>"  # with CREATE_CLUSTER or RUNNERS: the AKS subscriptions
      $env:RUNNERS = "1"           # step 12c: GitOps Manager's runners, their identities
                                   # and the job that installs them (Contributor on each
                                   # AKS subscription -- review before enabling)
      $env:RUNNERS_ENVIRONMENT_ID = "..."  # with RUNNERS
      $env:CLUSTER_MONITOR = "1"   # step 9a: the M2M client secret in the vault
      $env:ENVIRONMENTS = "1"      # step 12d: the environment workflows (network and DNS
                                   # from nothing): two identities, each with its own custom
                                   # role on each AKS subscription (AKS_SUBSCRIPTIONS), its
                                   # own state container and its own GitHub environment
                                   # (needs the GitHub CLI, gh, signed in as a repo admin).
                                   # Also lets setup run with no zone in hosted-zones.json
                                   # yet -- review before enabling
#>

param(
    # Used only when the registry is CREATED here. An existing registry keeps
    # its tier; change it with az acr update --sku if needed.
    [ValidateSet("Basic", "Standard", "Premium")]
    [string] $ContainerRegistrySku = "Basic"
)

$ErrorActionPreference = "Stop"

# Started from Windows PowerShell 5.1 -- the default "powershell" on Windows,
# which installing 7 does not replace. If pwsh is installed, run this script
# again under it: the environment variables pasted from Settings are inherited
# by the child process, so nothing needs re-entering. If not, say how to get it.
# Plain 5.1 syntax only in this block -- it has to parse there.
#
# Missing, or older than 7.1: offer to install or upgrade it with winget (asked
# first, never silent). Already running an old pwsh 7.0 itself: say how to
# upgrade -- the running pwsh cannot replace itself, and re-running it would
# only loop.
if ($PSVersionTable.PSVersion -lt [Version]"7.1") {
    function Find-Pwsh {
        $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        # A window opened before the install has the old PATH; look where the
        # installer puts it.
        $candidate = Join-Path $env:ProgramFiles "PowerShell\7\pwsh.exe"
        if (Test-Path $candidate) { return $candidate }
        return $null
    }
    function Get-PwshVersion([string] $Path) {
        try { return [Version](& $Path -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>$null | Select-Object -First 1) } catch { return $null }
    }
    function Confirm-Winget([string] $What) {
        if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
        $answer = Read-Host "$What with winget now? [y/N]"
        return ($answer -match '^(y|yes)$')
    }
    $wingetArgs = @("--id", "Microsoft.PowerShell", "--exact", "--source", "winget",
                    "--accept-source-agreements", "--accept-package-agreements")

    if ($PSVersionTable.PSEdition -eq "Core") {
        Write-Host "This is PowerShell $($PSVersionTable.PSVersion); 7.1 or later is required. Upgrade it, then run this script again:" -ForegroundColor Red
        Write-Host ""
        Write-Host "    winget upgrade --id Microsoft.PowerShell --source winget"
        exit 1
    }

    $pwsh = Find-Pwsh
    if ($pwsh) {
        $ver = Get-PwshVersion $pwsh
        if ($ver -and $ver -lt [Version]"7.1") {
            Write-Host "PowerShell $ver is installed ($pwsh); this script needs 7.1 or later."
            if (Confirm-Winget "Upgrade PowerShell") {
                & winget upgrade @wingetArgs
                $pwsh = Find-Pwsh
            } else {
                $pwsh = $null
            }
        }
    } else {
        Write-Host "This is Windows PowerShell $($PSVersionTable.PSVersion); this script needs PowerShell 7.1 or later (pwsh), which installs alongside it."
        if (Confirm-Winget "Install PowerShell 7") {
            & winget install @wingetArgs
            $pwsh = Find-Pwsh
        }
    }

    if ($pwsh) {
        Write-Host "Re-running under PowerShell 7 ($pwsh)..."
        & $pwsh -NoProfile -File $PSCommandPath -ContainerRegistrySku $ContainerRegistrySku
        exit $LASTEXITCODE
    }

    Write-Host ""
    Write-Host "PowerShell 7.1 or later is required (pwsh). Install it alongside Windows PowerShell, then run this script again:" -ForegroundColor Red
    Write-Host ""
    Write-Host "    winget install --id Microsoft.PowerShell --source winget"
    Write-Host ""
    Write-Host "No winget? https://aka.ms/powershell-release?tag=stable -- or run this from Azure Cloud Shell, which has it."
    exit 1
}

# ── Inputs (the Settings -> Terraform block) ──────────────────────────────────
$TenantId          = $env:AZURE_TENANT_ID
$SubscriptionId    = $env:SHARED_SERVICES_SUBSCRIPTION_ID
$Location          = $env:AZURE_LOCATION
$SharedRg          = $env:SHARED_SERVICES_RESOURCE_GROUP
$KeyVaultName      = $env:KEY_VAULT_NAME
$KeyVaultRg        = $env:KEY_VAULT_RESOURCE_GROUP
$AcrName           = $env:CONTAINER_REGISTRY_NAME
$AcrRg             = $env:CONTAINER_REGISTRY_RESOURCE_GROUP
$AgentVmName       = $env:AGENT_VM_NAME
$AgentVnetId       = $env:AGENT_VNET_ID
$AgentSubnetName   = $env:AGENT_SUBNET_NAME
$CostTagName       = $env:RESOURCE_TAG_NAME
$CostTagValue      = $env:RESOURCE_TAG_VALUE
# Unset: our own custom role, created below if it does not exist. Set: a role
# the customer chose (DNS Zone Contributor, or their own), used as is.
$CertDnsRoleIsOurs = -not $env:CERT_DNS_ROLE
$CertDnsRole       = if ($env:CERT_DNS_ROLE) { $env:CERT_DNS_ROLE } else { "AKSManagerCertManager" }

foreach ($pair in @(
    @{ Name = "AZURE_TENANT_ID";                 Value = $TenantId }
    @{ Name = "SHARED_SERVICES_SUBSCRIPTION_ID"; Value = $SubscriptionId }
    @{ Name = "AZURE_LOCATION";                  Value = $Location }
    @{ Name = "SHARED_SERVICES_RESOURCE_GROUP";  Value = $SharedRg }
    @{ Name = "KEY_VAULT_NAME";                  Value = $KeyVaultName }
    @{ Name = "KEY_VAULT_RESOURCE_GROUP";        Value = $KeyVaultRg }
)) {
    if ([string]::IsNullOrWhiteSpace($pair.Value)) {
        Write-Error "`$env:$($pair.Name) is required -- paste the block from Settings -> Terraform (Azure)."
        exit 1
    }
}

$Guid = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
if ($TenantId -notmatch $Guid)       { Write-Error "AZURE_TENANT_ID must be a GUID."; exit 1 }
if ($SubscriptionId -notmatch $Guid) { Write-Error "SHARED_SERVICES_SUBSCRIPTION_ID must be a GUID."; exit 1 }
if ([string]::IsNullOrWhiteSpace($CostTagName) -ne [string]::IsNullOrWhiteSpace($CostTagValue)) {
    Write-Error "RESOURCE_TAG_NAME and RESOURCE_TAG_VALUE go together: set both or neither."
    exit 1
}
if ($AcrName -and -not $AcrRg) { $AcrRg = $SharedRg }

$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $RepoRoot

# Derived, like AWS's eksmanager-tfstate-<account>: every run and every
# operator lands on the same state. Storage account names are 3-24 lowercase
# letters and digits and globally unique, so the full subscription ID does not
# fit; 12 hex digits of it make a clash with someone else's account unlikely.
$StateAccount   = "aksmanagertf" + ($SubscriptionId -replace '-', '').Substring(0, 12).ToLower()
$StateContainer = "tfstate"
$StateKey       = "lets-encrypt.tfstate"
$CertIdentity   = "id-aksmanager-letsencrypt"
$AppSecretName  = "global-bootstrap-github-app"
$GithubRepoName = "aksmanager-bootstrap"

# The certificate job and what it runs in. Fixed names, like the AWS
# eksmanager-lets-encrypt project, so every run and every operator lands on the
# same resources.
$LogWorkspace   = "log-aksmanager-bootstrap"
$JobEnvironment = "cae-aksmanager-bootstrap"
$JobName        = "job-aksmanager-letsencrypt"
# az is needed inside the job: Terraform's azurerm backend cannot use a
# Container Apps managed identity directly (hashicorp/terraform#37268), so the
# job signs in with az login --identity and Terraform uses that login.
$JobImage       = "mcr.microsoft.com/azure-cli:latest"
# Weekly, Monday 03:17 UTC. Certificates renew inside 30 days of expiry, so a
# failed week leaves three more attempts before anything lapses.
$JobCron        = "17 3 * * 1"
$GithubIdentity = "id-aksmanager-github"
$JobStarterRole = "AKSManagerJobStarter"

# What this script creates is tagged like everything else GitOps Manager makes.
# managed_by names the bootstrap, not the agent: the agent treats these as
# another tool's resources and never deletes or reconfigures them.
$Tags = [ordered]@{ AKSManager = "Managed"; deployed_by = "GitOpsManager"; managed_by = "AKSManagerBootstrap" }
if ($CostTagName) { $Tags[$CostTagName] = $CostTagValue }
$TagArgs = @($Tags.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" })


# Inputs used only by the opt-in steps (9a, 12b, 12c).
$M2mClientSecret   = $env:EKSMANAGER_CLIENT_SECRET
$M2mSecretName  = "m2m-client-secret"
$IdentitiesIdentity  = "id-aksmanager-identities"
$IdentitiesContainer = "tfstate-identities"
$NodePoolRole        = "AKSManagerNodePoolOperator"
$AppIdentityRole     = "AKSManagerAppIdentityOperator"
$AksSubs = @(@($SubscriptionId) + @(([string]$env:AKS_SUBSCRIPTIONS) -split '[,\s]+' | Where-Object { $_ }) |
             ForEach-Object { $_.Trim().ToLower() } | Sort-Object -Unique)
foreach ($s in $AksSubs) { if ($s -notmatch $Guid) { Write-Error "AKS_SUBSCRIPTIONS: '$s' is not a subscription ID."; exit 1 } }
# Opt-in features (see the help above). Anything but 1 or true is off.
$zoneGrantsEnabled     = $env:ZONE_GRANTS     -in @("1", "true")
$createClusterEnabled  = $env:CREATE_CLUSTER  -in @("1", "true")
$runnersEnabled        = $env:RUNNERS         -in @("1", "true")
$clusterMonitorEnabled = $env:CLUSTER_MONITOR -in @("1", "true")
$environmentsEnabled   = $env:ENVIRONMENTS    -in @("1", "true")

# ── Helpers ───────────────────────────────────────────────────────────────────

# az with JSON output parsed. Returns @{ Ok; Data; Err }. Never throws, so the
# caller decides what a failure means (NotFound is often the expected answer).
function Invoke-Az {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]] $AzArgs)
    $errFile = [System.IO.Path]::GetTempFileName()
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & az @AzArgs --only-show-errors -o json 2>$errFile
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $err = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
    $data = $null
    if ($rc -eq 0 -and $out) {
        try { $data = ($out -join "`n") | ConvertFrom-Json } catch { $data = $out }
    }
    return @{ Ok = ($rc -eq 0); Data = $data; Err = ("$err").Trim() }
}

function Assert-Az {
    param([string] $What, [hashtable] $Result)
    if (-not $Result.Ok) {
        Write-Error "$What failed:`n$($Result.Err)"
        exit 1
    }
    return $Result.Data
}

function Test-NotFound([string] $Err) {
    return ($Err -match 'NotFound|ResourceNotFound|could not be found|was not found|does not exist|SecretNotFound|ResourceGroupNotFound')
}

function Get-ManagedBy($TagObject) {
    if (-not $TagObject) { return "" }
    foreach ($p in $TagObject.PSObject.Properties) {
        $k = ($p.Name -replace '[^A-Za-z0-9]', '').ToLower()
        if ($k -eq 'managedby') { return [string]$p.Value }
    }
    return ""
}

# Merge our tags onto an existing resource only when nobody owns it yet --
# the same rule as the app's retag. Never replaces tags.
function Add-TagsIfUnowned([string] $ResourceId, $ExistingTags) {
    if (Get-ManagedBy $ExistingTags) { return }
    $r = Invoke-Az tag update --resource-id $ResourceId --operation merge --tags @TagArgs
    if (-not $r.Ok) { Write-Warning "Could not tag $ResourceId -- $($r.Err)" }
}

# Role assignment, created only if missing. By object ID, never by name, so it
# needs no Graph lookup.
function Grant-Role([string] $PrincipalId, [string] $PrincipalType, [string] $Role, [string] $Scope, [string] $Label) {
    $existing = Invoke-Az role assignment list --assignee-object-id $PrincipalId --role $Role --scope $Scope
    if ($existing.Ok -and @($existing.Data).Count -gt 0) {
        Write-Host "  = $Label already has '$Role'"
        return
    }
    $r = Invoke-Az role assignment create --assignee-object-id $PrincipalId --assignee-principal-type $PrincipalType `
        --role $Role --scope $Scope --description "GitOps Manager bootstrap"
    if (-not $r.Ok) {
        Write-Error "Could not grant '$Role' to $Label on $Scope`n$($r.Err)"
        exit 1
    }
    Write-Host "  + $Label granted '$Role'"
}

# Data-plane calls right after a role assignment can be refused for a few
# minutes while it propagates. Retries only on authorization errors.
function Invoke-AzRetryAuth {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]] $AzArgs)
    for ($i = 1; $i -le 12; $i++) {
        $r = Invoke-Az @AzArgs
        if ($r.Ok -or $r.Err -notmatch 'Forbidden|AuthorizationFailed|does not have (secrets|authorization)|403') { return $r }
        Write-Host "    (waiting for a new role assignment to take effect, $i/12)"
        Start-Sleep -Seconds 15
    }
    return $r
}

# Used by the opt-in steps 9a and 12c only; the tested steps keep az.
$script:VaultToken = $null
function Invoke-VaultSecret {
    param([string] $Vault, [string] $Name, [switch] $Deleted)
    if (-not $script:VaultToken) {
        $t = Invoke-Az account get-access-token --resource "https://vault.azure.net" --query accessToken
        if (-not $t.Ok) { return @{ Ok = $false; Data = $null; Err = "Could not get a Key Vault token from az: $($t.Err)" } }
        $script:VaultToken = [string]$t.Data
    }
    $collection = if ($Deleted) { "deletedsecrets" } else { "secrets" }
    $uri = "https://$Vault.vault.azure.net/$collection/$([uri]::EscapeDataString($Name))?api-version=7.4"
    try {
        $r = Invoke-RestMethod -Method Get -Uri $uri -Headers @{ Authorization = "Bearer $($script:VaultToken)" }
        return @{ Ok = $true; Data = $r; Err = "" }
    } catch {
        $code = $_.Exception.Response.StatusCode.value__
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        $word = switch ($code) {
            404     { "SecretNotFound" }
            403     { "Forbidden" }
            401     { "Unauthorized" }
            $null   { "No response" }
            default { "HTTP $code" }
        }
        return @{ Ok = $false; Data = $null; Err = "$word -- $detail" }
    }
}

# Write a secret, the same way: PowerShell to the vault's REST API with a token
# from az. Tagged like everything this script makes, so it shows whose it is.
function Set-VaultSecret {
    param([string] $Vault, [string] $Name, [string] $Value, [string] $ContentType = "")
    if (-not $script:VaultToken) {
        $t = Invoke-Az account get-access-token --resource "https://vault.azure.net" --query accessToken
        if (-not $t.Ok) { return @{ Ok = $false; Data = $null; Err = "Could not get a Key Vault token from az: $($t.Err)" } }
        $script:VaultToken = [string]$t.Data
    }
    $uri = "https://$Vault.vault.azure.net/secrets/$([uri]::EscapeDataString($Name))?api-version=7.4"
    $body = @{ value = $Value; tags = $Tags; contentType = $ContentType } | ConvertTo-Json -Compress
    try {
        $r = Invoke-RestMethod -Method Put -Uri $uri -ContentType "application/json" -Body $body `
            -Headers @{ Authorization = "Bearer $($script:VaultToken)" }
        return @{ Ok = $true; Data = $r; Err = "" }
    } catch {
        $code = $_.Exception.Response.StatusCode.value__
        $detail = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        $word = switch ($code) {
            409     { "Conflict" }
            403     { "Forbidden" }
            401     { "Unauthorized" }
            $null   { "No response" }
            default { "HTTP $code" }
        }
        return @{ Ok = $false; Data = $null; Err = "$word -- $detail" }
    }
}

# Invoke-VaultSecret with the same wait as Invoke-AzRetryAuth: a role granted
# moments ago (step 5 or 7) can take a few minutes to apply to the vault.
function Invoke-VaultSecretRetryAuth {
    param([string] $Vault, [string] $Name, [switch] $Deleted)
    for ($i = 1; $i -le 12; $i++) {
        $r = Invoke-VaultSecret -Vault $Vault -Name $Name -Deleted:$Deleted
        if ($r.Ok -or $r.Err -notmatch 'Forbidden') { return $r }
        Write-Host "    (waiting for a new role assignment to take effect, $i/12)"
        Start-Sleep -Seconds 15
    }
    return $r
}

function Get-TokenOid {
    $t = Invoke-Az account get-access-token --query accessToken
    if (-not $t.Ok) { return "" }
    $payload = ([string]$t.Data).Split('.')[1].Replace('-', '+').Replace('_', '/')
    switch ($payload.Length % 4) { 2 { $payload += '==' } 3 { $payload += '=' } }
    return (([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload))) | ConvertFrom-Json).oid
}

Write-Host "================================================================"
Write-Host "AKS Manager bootstrap -- phase 1 (Let's Encrypt)"
Write-Host "================================================================"

# ── 1. Preflight ─────────────────────────────────────────────────────────────
# az containerapp / monitor log-analytics are extensions on some az versions:
# let az install them without prompting, for this run only.
$env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL = "yes_without_prompt"
# The Azure CLI is the one tool this needs. On Windows, offer winget if it is
# missing (asked first). Its installer's PATH change does not reach this
# window, so the usual install folder is added for this run.
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    $azDir = Join-Path $env:ProgramFiles "Microsoft SDKs\Azure\CLI2\wbin"
    if (-not (Test-Path (Join-Path $azDir "az.cmd")) -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        if ((Read-Host "The Azure CLI (az) is required and not installed. Install it with winget now? [y/N]") -match '^(y|yes)$') {
            & winget install --id Microsoft.AzureCLI --exact --source winget --accept-source-agreements --accept-package-agreements
        }
    }
    if (Test-Path (Join-Path $azDir "az.cmd")) { $env:PATH = "$azDir;$env:PATH" }
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        Write-Error "The Azure CLI (az) is required and is not on PATH: winget install --id Microsoft.AzureCLI (or run this from Azure Cloud Shell)."
        exit 1
    }
}
# Opt-in: ENVIRONMENTS=1. Step 12d makes two GitHub environments with the
# GitHub CLI; said now, not after everything else has run.
if ($environmentsEnabled -and -not (Get-Command gh -ErrorAction SilentlyContinue)) {
    Write-Error "ENVIRONMENTS=1 needs the GitHub CLI (gh) on PATH, signed in (gh auth login) as an admin of this repo: step 12d creates the workflows' GitHub environments with it."
    exit 1
}
if (-not (Test-Path "hosted-zones.json") -and -not $environmentsEnabled) {
    Write-Error "hosted-zones.json not found in $RepoRoot. Copy example-hosted-zones.json, fill it in and commit it."
    exit 1
}

$account = Assert-Az "Reading the az login" (Invoke-Az account show)
if ($account.tenantId -ne $TenantId) {
    Write-Error "az is signed in to tenant $($account.tenantId), not $TenantId. Run: az login --tenant $TenantId"
    exit 1
}
Assert-Az "Selecting subscription $SubscriptionId" (Invoke-Az account set --subscription $SubscriptionId) | Out-Null
Write-Host "Signed in as $($account.user.name) ($($account.user.type)); subscription $SubscriptionId"

$OperatorOid  = Get-TokenOid
$OperatorType = if ($account.user.type -eq "servicePrincipal") { "ServicePrincipal" } else { "User" }
if (-not $OperatorOid) { Write-Error "Could not read your object ID from the az token."; exit 1 }

# Direct assignments only; Owner through a group does not show here, so this
# warns rather than stops -- the first role grant below fails clearly anyway.
$myRoles = Invoke-Az role assignment list --assignee-object-id $OperatorOid --scope "/subscriptions/$SubscriptionId" `
    --include-inherited --query "[].roleDefinitionName"
if ($myRoles.Ok -and -not (@($myRoles.Data) | Where-Object { $_ -in @("Owner", "User Access Administrator", "Role Based Access Control Administrator") })) {
    Write-Warning "No direct Owner / User Access Administrator on the subscription found for you. If it comes through a group, ignore this; otherwise the role grants below will fail."
}

# The zone file. Read here with the same rules as scripts/hosted_zones_tfvars.py,
# which the workflow and the job run before anything is issued -- so setup
# needs no Python, and a file that passes one passes the other. Keyed by zone
# name, as the job's Terraform keys its certificates.
function Read-HostedZones([string] $Path) {
    try { $doc = Get-Content $Path -Raw | ConvertFrom-Json } catch {
        Write-Error "$Path is not valid JSON: $($_.Exception.Message)"
        exit 1
    }
    $problems = @()
    $email = [string]$doc.'acme-email'
    if (-not $email) { $problems += "missing top-level 'acme-email' -- Let's Encrypt requires a registration contact, and it is where expiry warnings go" }
    elseif ($email -notmatch '@') { $problems += "acme-email '$email' does not look like an address" }
    $staging = $doc.'acme-staging'
    if ($null -eq $staging) { $staging = $false }
    elseif ($staging -isnot [bool]) { $problems += "acme-staging must be true or false, not '$staging'" }

    $zones = @($doc.'hosted-zones' | Where-Object { $_ })
    if ($zones.Count -eq 0 -and -not $environmentsEnabled) { $problems += "no 'hosted-zones' entries" }
    $resolved = [ordered]@{}
    $seenSecret = @{}
    for ($i = 0; $i -lt $zones.Count; $i++) {
        $z = $zones[$i]
        $name = [string]$z.'public-dns-zone'
        $where = if ($name) { $name } else { "entry $i" }
        foreach ($field in @("dns-zone-prefix", "public-dns-zone", "subscription", "resource-group")) {
            if (-not $z.$field) { $problems += "${where}: missing '$field'" }
        }
        $prefix = [string]$z.'dns-zone-prefix'
        if ($prefix) {
            # Lower-case letters, digits and dashes only (11 Nov 2026): the prefix
            # names the secret <prefix>-dns-zone-certs as written.
            if ($prefix -cnotmatch '^[a-z0-9-]+$') { $problems += "${where}: dns-zone-prefix '$prefix' may contain only lower-case letters, digits and '-'" }
            elseif ($seenSecret.ContainsKey($prefix)) { $problems += "${where}: dns-zone-prefix '$prefix' is used by $($seenSecret[$prefix]) as well" }
            else { $seenSecret[$prefix] = $where }
        }
        $sub = [string]$z.subscription
        if ($sub -and $sub -notmatch '^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$') { $problems += "${where}: subscription '$sub' is not a subscription ID (GUID)" }
        $rg = [string]$z.'resource-group'
        if ($rg -and $rg -notmatch '^[\w\-.()]{1,90}(?<!\.)$') { $problems += "${where}: resource-group '$rg' is not a valid resource group name" }
        if ($name) {
            if ($resolved.Contains($name)) { $problems += "${name}: listed more than once" }
            $resolved[$name] = [pscustomobject]@{
                dns_zone_prefix = $prefix
                public_dns_zone = $name
                subscription_id = $sub
                resource_group  = $rg
            }
        }
    }
    if ($problems.Count -gt 0) {
        Write-Host "$Path has problems:" -ForegroundColor Red
        foreach ($p in $problems) { Write-Host "  - $p" }
        exit 1
    }
    Write-Host "OK: $($resolved.Count) zone(s) valid, acme-email=$email"
    if ($staging) { Write-Host "NOTE: acme-staging is true -- certificates chain to an untrusted root." }
    foreach ($z in $resolved.Values) {
        Write-Host ("  {0,-10} {1}  subscription={2}  rg={3}" -f $z.dns_zone_prefix, $z.public_dns_zone, $z.subscription_id, $z.resource_group)
    }
    return [pscustomobject]@{
        acme_email       = $email
        acme_use_staging = $staging
        hosted_zones     = [pscustomobject]$resolved
    }
}
if ($environmentsEnabled -and -not (Test-Path "hosted-zones.json")) {
    # Opt-in: ENVIRONMENTS=1. No zone list yet: environment-dns.yml makes the
    # first zone, and needs this setup to have run first.
    Write-Host "hosted-zones.json not found: no zones yet (ENVIRONMENTS=1). environment-dns.yml needs the file, with your acme-email, before it makes one."
    $zonesDoc = [pscustomobject]@{ acme_email = ""; acme_use_staging = $false; hosted_zones = [pscustomobject]@{} }
} else {
$zonesDoc = Read-HostedZones "hosted-zones.json"
}

# ── 2. Resource providers ────────────────────────────────────────────────────
Write-Host ""
Write-Host "Resource providers"
foreach ($ns in @("Microsoft.KeyVault", "Microsoft.Storage", "Microsoft.ManagedIdentity", "Microsoft.Network",
                  "Microsoft.App", "Microsoft.OperationalInsights") + $(if ($AcrName) { @("Microsoft.ContainerRegistry") } else { @() })) {
    $state = Invoke-Az provider show --namespace $ns --query registrationState
    if ($state.Ok -and $state.Data -eq "Registered") { Write-Host "  = $ns"; continue }
    Assert-Az "Registering $ns" (Invoke-Az provider register --namespace $ns --wait) | Out-Null
    Write-Host "  + $ns registered"
}

# ── 3. Resource groups ───────────────────────────────────────────────────────
Write-Host ""
Write-Host "Resource groups"
foreach ($rg in @($SharedRg, $KeyVaultRg) + $(if ($AcrName) { @($AcrRg) } else { @() }) | Select-Object -Unique) {
    $g = Invoke-Az group show --name $rg
    if ($g.Ok) {
        Write-Host "  = $rg"
        Add-TagsIfUnowned $g.Data.id $g.Data.tags
        continue
    }
    if (-not (Test-NotFound $g.Err)) { Write-Error "Could not read resource group $rg`n$($g.Err)"; exit 1 }
    # Created untagged, then merge-tagged -- `group create --tags` on an
    # existing group would replace its tags.
    $c = Assert-Az "Creating resource group $rg" (Invoke-Az group create --name $rg --location $Location)
    Add-TagsIfUnowned $c.id $null
    Write-Host "  + $rg created in $Location"
}

# ── 4. Terraform state ───────────────────────────────────────────────────────
Write-Host ""
Write-Host "Terraform state: $StateAccount / $StateContainer"
$sa = Invoke-Az storage account show --name $StateAccount --resource-group $SharedRg
$StatePreexisted = $sa.Ok
if (-not $sa.Ok) {
    if (-not (Test-NotFound $sa.Err)) { Write-Error "Could not read storage account $StateAccount`n$($sa.Err)"; exit 1 }
    $avail = Assert-Az "Checking the name $StateAccount" (Invoke-Az storage account check-name --name $StateAccount)
    if (-not $avail.nameAvailable) {
        Write-Error "The storage account name $StateAccount is taken elsewhere in Azure ($($avail.reason)). Storage account names are global; this one is derived from the subscription ID, so this is a rare clash -- tell GitOps Manager support."
        exit 1
    }
    # The state holds the ACME account key and every certificate's private key:
    # Entra ID access only, never an account key.
    $sa = Invoke-Az storage account create --name $StateAccount --resource-group $SharedRg --location $Location `
        --sku Standard_LRS --kind StorageV2 --allow-shared-key-access false --allow-blob-public-access false `
        --min-tls-version TLS1_2 --tags @TagArgs
    Assert-Az "Creating storage account $StateAccount" $sa | Out-Null
    Write-Host "  + storage account created"
} else {
    Write-Host "  = storage account exists"
}
$StateAccountId = (Assert-Az "Reading $StateAccount" (Invoke-Az storage account show --name $StateAccount --resource-group $SharedRg)).id
$ContainerScope = "$StateAccountId/blobServices/default/containers/$StateContainer"

# Blob data access before the container: creating it uses --auth-mode login.
Grant-Role $OperatorOid $OperatorType "Storage Blob Data Contributor" $StateAccountId "you"
$exists = Invoke-AzRetryAuth storage container exists --name $StateContainer --account-name $StateAccount --auth-mode login
if (-not ($exists.Ok -and $exists.Data.exists)) {
    Assert-Az "Creating container $StateContainer" (Invoke-AzRetryAuth storage container create --name $StateContainer `
        --account-name $StateAccount --auth-mode login) | Out-Null
    Write-Host "  + container $StateContainer created"
} else {
    Write-Host "  = container $StateContainer exists"
}

# ── 5. Key Vault ─────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "Key Vault: $KeyVaultName"
$kv = Invoke-Az keyvault show --name $KeyVaultName --resource-group $KeyVaultRg
if ($kv.Ok) {
    if (-not $kv.Data.properties.enableRbacAuthorization) {
        Write-Error @"
Key Vault $KeyVaultName uses access policies, not Azure RBAC.

This script will not switch it: changing the permission model cuts off everyone
who relies on the access policies, the agent included. Switch it deliberately
(Access configuration -> Azure role-based access control) after granting the
equivalent roles, or use a different vault.
"@
        exit 1
    }
    if ($kv.Data.properties.networkAcls -and $kv.Data.properties.networkAcls.defaultAction -eq "Deny") {
        Write-Warning "Key Vault $KeyVaultName restricts network access. The scheduled certificate job runs from public Container Apps addresses and will need to be allowed in."
    }
    Write-Host "  = exists (RBAC)"
    Add-TagsIfUnowned $kv.Data.id $kv.Data.tags
} else {
    if (-not (Test-NotFound $kv.Err)) { Write-Error "Could not read Key Vault $KeyVaultName`n$($kv.Err)"; exit 1 }
    $deleted = Invoke-Az keyvault list-deleted --resource-type vault --query "[?name=='$KeyVaultName']"
    if ($deleted.Ok -and @($deleted.Data).Count -gt 0) {
        Write-Error @"
A deleted Key Vault named $KeyVaultName is still held by soft delete, so the name
cannot be used. Either recover it:

    az keyvault recover --name $KeyVaultName

or choose a different KEY_VAULT_NAME. It is not purged automatically.
"@
        exit 1
    }
    $kv = Invoke-Az keyvault create --name $KeyVaultName --resource-group $KeyVaultRg --location $Location `
        --enable-rbac-authorization true --enable-purge-protection true --retention-days 90 --tags @TagArgs
    Assert-Az "Creating Key Vault $KeyVaultName" $kv | Out-Null
    Write-Host "  + created (RBAC, purge protection, 90-day soft delete)"
    $kv = Invoke-Az keyvault show --name $KeyVaultName --resource-group $KeyVaultRg
}
$KeyVaultId = $kv.Data.id
Grant-Role $OperatorOid $OperatorType "Key Vault Secrets Officer" $KeyVaultId "you"

# ── 6. Container registry (optional in phase 1) ──────────────────────────────
if ($AcrName) {
    Write-Host ""
    Write-Host "Container registry: $AcrName"
    $acr = Invoke-Az acr show --name $AcrName --resource-group $AcrRg
    if ($acr.Ok) {
        Write-Host "  = exists ($($acr.Data.sku.name))"
        if ($PSBoundParameters.ContainsKey("ContainerRegistrySku") -and $acr.Data.sku.name -ne $ContainerRegistrySku) {
            Write-Warning "$AcrName is $($acr.Data.sku.name); -ContainerRegistrySku $ContainerRegistrySku applies only to a new registry, so it was left as is. To change it: az acr update -n $AcrName --sku $ContainerRegistrySku"
        }
        Add-TagsIfUnowned $acr.Data.id $acr.Data.tags
    } else {
        if (-not (Test-NotFound $acr.Err)) { Write-Error "Could not read registry $AcrName`n$($acr.Err)"; exit 1 }
        $avail = Assert-Az "Checking the name $AcrName" (Invoke-Az acr check-name --name $AcrName)
        if (-not $avail.nameAvailable) { Write-Error "Registry name $AcrName is taken elsewhere in Azure: $($avail.message)"; exit 1 }
        Assert-Az "Creating registry $AcrName" (Invoke-Az acr create --name $AcrName --resource-group $AcrRg `
            --location $Location --sku $ContainerRegistrySku --admin-enabled false --tags @TagArgs) | Out-Null
        Write-Host "  + created ($ContainerRegistrySku, admin user disabled)"
    }
}

# ── 7. Certificate job identity and its roles ────────────────────────────────
Write-Host ""
Write-Host "Certificate identity: $CertIdentity"
$id = Invoke-Az identity show --name $CertIdentity --resource-group $SharedRg
if (-not $id.Ok) {
    if (-not (Test-NotFound $id.Err)) { Write-Error "Could not read identity $CertIdentity`n$($id.Err)"; exit 1 }
    $id = Invoke-Az identity create --name $CertIdentity --resource-group $SharedRg --location $Location --tags @TagArgs
    Assert-Az "Creating identity $CertIdentity" $id | Out-Null
    Write-Host "  + created"
} else {
    Write-Host "  = exists"
}
$CertPrincipalId = $id.Data.principalId
Grant-Role $CertPrincipalId "ServicePrincipal" "Key Vault Secrets Officer" $KeyVaultId $CertIdentity
Grant-Role $CertPrincipalId "ServicePrincipal" "Storage Blob Data Contributor" $ContainerScope $CertIdentity

# The DNS-01 role. By default our own custom role, AKSManagerCertManager: TXT
# records in a public zone and nothing else (the same definition as
# example-cert-manager-role.json). Created when missing and assignable in every
# subscription that holds a zone. An existing definition's permissions are
# never changed -- a customer may have narrowed it -- only missing subscriptions
# are added to where it can be assigned. Never deleted.
#
# With CERT_DNS_ROLE set, that role is used as is and nothing is created.
$zoneSubs = @($zonesDoc.hosted_zones.PSObject.Properties.Value | ForEach-Object { [string]$_.subscription_id } |
              Where-Object { $_ } | Sort-Object -Unique)
$zoneScopes = @($zoneSubs | ForEach-Object { "/subscriptions/$_" })
$firstScope = if ($zoneScopes.Count -gt 0) { $zoneScopes[0] } else { "/subscriptions/$SubscriptionId" }
# Opt-in: ENVIRONMENTS=1. A zone environment-dns.yml makes later is in an AKS
# subscription, so those count as zone subscriptions from the start: the role
# below is assignable there (and can be created with no zone listed yet), and
# with ZONE_GRANTS=1 step 12's conditional grant covers them, so a zone made
# later in any of them needs no setup run. $firstScope is left as it was.
if ($environmentsEnabled) {
    $zoneSubs = @(@($zoneSubs) + @($AksSubs) | Sort-Object -Unique)
    $zoneScopes = @($zoneSubs | ForEach-Object { "/subscriptions/$_" })
}

function Get-RoleDefinition([string] $Name, [string] $Scope) {
    $r = Invoke-Az role definition list --name $Name --scope $Scope
    if ($r.Ok -and @($r.Data).Count -gt 0) { return @($r.Data)[0] }
    return $null
}

Write-Host ""
Write-Host "DNS-01 role: $CertDnsRole"
$roleDef = Get-RoleDefinition $CertDnsRole $firstScope
if ($CertDnsRoleIsOurs) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-certmanager-role-$([guid]::NewGuid().ToString('N')).json"
    try {
        if (-not $roleDef) {
            ([ordered]@{
                Name             = $CertDnsRole
                IsCustom         = $true
                Description      = "GitOps Manager: write TXT records in a public DNS zone for Let's Encrypt DNS-01 validation. Nothing else."
                Actions          = @(
                    "Microsoft.Network/dnsZones/read",
                    "Microsoft.Network/dnsZones/TXT/read",
                    "Microsoft.Network/dnsZones/TXT/write",
                    "Microsoft.Network/dnsZones/TXT/delete")
                NotActions       = @()
                DataActions      = @()
                NotDataActions   = @()
                AssignableScopes = $zoneScopes
            } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
            Assert-Az "Creating role $CertDnsRole (needs Owner or User Access Administrator on $($zoneScopes -join ', '))" `
                (Invoke-Az role definition create --role-definition "@$tmp") | Out-Null
            Write-Host "  + created, assignable in $($zoneScopes -join ', ')"

            # A new definition takes a while to be visible to role assignment.
            for ($i = 1; $i -le 12 -and -not $roleDef; $i++) {
                Start-Sleep -Seconds 10
                $roleDef = Get-RoleDefinition $CertDnsRole $firstScope
            }
            if (-not $roleDef) { Write-Error "Role $CertDnsRole was created but is not visible yet. Run this script again in a few minutes."; exit 1 }
        } else {
            $have = @($roleDef.assignableScopes)
            $add = @($zoneScopes | Where-Object { $have -notcontains $_ })
            if ($add.Count -eq 0) {
                Write-Host "  = exists"
            } else {
                $perm = @($roleDef.permissions)[0]
                ([ordered]@{
                    Id               = $roleDef.name          # the definition's GUID
                    Name             = $roleDef.roleName
                    IsCustom         = $true
                    Description      = $roleDef.description
                    Actions          = @($perm.actions)
                    NotActions       = @($perm.notActions)
                    DataActions      = @($perm.dataActions)
                    NotDataActions   = @($perm.notDataActions)
                    AssignableScopes = @($have + $add)
                } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
                Assert-Az "Adding $($add -join ', ') to where $CertDnsRole can be assigned" `
                    (Invoke-Az role definition update --role-definition "@$tmp") | Out-Null
                Write-Host "  ~ now assignable in $($add -join ', ') as well (permissions unchanged)"
            }
        }
    } finally {
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
} elseif (-not $roleDef) {
    Write-Error @"
The role '$CertDnsRole' (from CERT_DNS_ROLE) does not exist, or is not assignable in $firstScope.

Unset CERT_DNS_ROLE to have this script create its own TXT-only role, AKSManagerCertManager,
or create '$CertDnsRole' yourself first.
"@
    exit 1
} else {
    Write-Host "  = exists (CERT_DNS_ROLE)"
}
foreach ($z in $zonesDoc.hosted_zones.PSObject.Properties.Value) {
    $zoneId = "/subscriptions/$($z.subscription_id)/resourceGroups/$($z.resource_group)/providers/Microsoft.Network/dnszones/$($z.public_dns_zone)"
    $zone = Invoke-Az network dns zone show --ids $zoneId
    if (-not $zone.Ok) {
        Write-Error "Public zone $($z.public_dns_zone) not found at $zoneId -- hosted-zones.json must list zones that exist.`n$($zone.Err)"
        exit 1
    }
    Grant-Role $CertPrincipalId "ServicePrincipal" $CertDnsRole $zoneId "$CertIdentity on $($z.public_dns_zone)"
}

# ── 8. Vault guard ───────────────────────────────────────────────────────────
# Manual wins where they overlap. A <prefix>-dns-zone-certs that the pipeline
# did not write is a certificate somebody saved by hand; Terraform would fail
# "already exists" on it, or -- if it is soft-deleted -- recover it and write
# over it. Such zones are left out of this run, and the rest go ahead.
Write-Host ""
Write-Host "Vault guard"
$blocked = @()
$kept = [ordered]@{}
foreach ($p in $zonesDoc.hosted_zones.PSObject.Properties) {
    $z = $p.Value
    $secret = "$($z.dns_zone_prefix)-dns-zone-certs"
    $live = Invoke-AzRetryAuth keyvault secret show --vault-name $KeyVaultName --name $secret --query "{tags:tags}"
    if ($live.Ok) {
        $owner = Get-ManagedBy $live.Data.tags
        if ($owner -ne "Terraform") {
            $blocked += "$($z.public_dns_zone): $secret is a manually saved certificate (managed_by='$owner'). Give this zone a different dns-zone-prefix in hosted-zones.json."
            continue
        }
    } elseif (Test-NotFound $live.Err) {
        $gone = Invoke-AzRetryAuth keyvault secret show-deleted --vault-name $KeyVaultName --name $secret --query "{tags:tags}"
        if ($gone.Ok -and (Get-ManagedBy $gone.Data.tags) -ne "Terraform") {
            $blocked += "$($z.public_dns_zone): $secret was deleted but not purged, and is not the pipeline's. Purge it (az keyvault secret purge --vault-name $KeyVaultName --name $secret) or choose a different prefix."
            continue
        }
    } else {
        Write-Error "Could not read $secret in $KeyVaultName`n$($live.Err)"
        exit 1
    }
    $kept[$p.Name] = $z
    Write-Host "  ok $($z.dns_zone_prefix) -> $secret"
}
foreach ($b in $blocked) { Write-Warning "SKIPPED $b" }
if ($kept.Count -eq 0 -and -not ($environmentsEnabled -and @($zonesDoc.hosted_zones.PSObject.Properties).Count -eq 0)) {
    Write-Error "Every zone was skipped by the vault guard -- nothing to issue."
    exit 1
}

# ── 9. The bootstrap GitHub App ──────────────────────────────────────────────
# The App's credentials live only in the Key Vault (written there by the
# bootstrap App install). Read with your az login: the org and repo IDs name
# the workflow's federated credential, and one token writes the pinned file.
Write-Host ""
Write-Host "GitHub App: $AppSecretName"
$app = Invoke-AzRetryAuth keyvault secret show --vault-name $KeyVaultName --name $AppSecretName --query value
if (-not $app.Ok) {
    Write-Error "Could not read $AppSecretName from $KeyVaultName -- install the AKS Manager bootstrap GitHub App from Settings first.`n$($app.Err)"
    exit 1
}
$appCreds  = ([string]$app.Data) | ConvertFrom-Json
$GithubOrg = $appCreds.githubOrg
$GithubInstallId = $appCreds.installId
# Immutable IDs: GitHub's OIDC sub claim names them for repos created after
# 15 July 2026. Empty for an older install, which gets the legacy sub instead.
$GithubOwnerId = [string]$appCreds.githubOwnerId
$GithubRepoId  = [string]$appCreds.githubRepoId
if (-not ($appCreds.appId -and $appCreds.privateKey -and $GithubInstallId -and $GithubOrg)) {
    Write-Error "$AppSecretName in $KeyVaultName is incomplete (needs appId, installId, privateKey, githubOrg). Reinstall the bootstrap GitHub App from Settings."
    exit 1
}
Write-Host "  = $GithubOrg/$GithubRepoName"

function ConvertTo-Base64Url([byte[]] $Bytes) {
    [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$jwtUnsigned = (ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes('{"alg":"RS256","typ":"JWT"}'))) + "." +
               (ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes("{`"iat`":$($now - 60),`"exp`":$($now + 540),`"iss`":`"$($appCreds.appId)`"}")))
$rsa = [System.Security.Cryptography.RSA]::Create()
$rsa.ImportFromPem([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($appCreds.privateKey)))
$sig = $rsa.SignData([System.Text.Encoding]::UTF8.GetBytes($jwtUnsigned),
    [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
$appJwt = "$jwtUnsigned.$(ConvertTo-Base64Url $sig)"
$rsa.Dispose()
Remove-Variable appCreds, app -ErrorAction SilentlyContinue

$installToken = (Invoke-RestMethod -Method Post `
    -Uri "https://api.github.com/app/installations/$GithubInstallId/access_tokens" `
    -Headers @{ Authorization = "Bearer $appJwt"; Accept = "application/vnd.github+json" }).token
Remove-Variable appJwt -ErrorAction SilentlyContinue
if (-not $installToken) { Write-Error "Could not get a GitHub App installation token."; exit 1 }

# ── 9a. The M2M client secret ────────────────────────────────────────────────
# Opt-in: CLUSTER_MONITOR=1.
if ($clusterMonitorEnabled) {
# The cluster monitor (the agentless replacement for the agent's cache) signs
# in to the GUI with the M2M client. The Azure agent never needed this: it gets
# the secret from its install bundle. The monitor has no bundle, so the secret
# is kept in the client's Key Vault, which its managed identity reads.
#
# Always the Settings block's value: the M2M client lives in the GUI's Cognito,
# so its secret is the source of truth, and a stored copy that differs is
# stale (a rotated client). Rewritten only when it differs, so a re-run does
# not add a version for nothing.
Write-Host ""
Write-Host "M2M client secret: $M2mSecretName"
if ([string]::IsNullOrWhiteSpace($M2mClientSecret)) {
    Write-Warning "EKSMANAGER_CLIENT_SECRET is not set, so $M2mSecretName was not stored. The cluster monitor needs it: paste the whole Settings -> Terraform (Azure) block and run setup again."
} else {
    $m2m = Invoke-VaultSecretRetryAuth -Vault $KeyVaultName -Name $M2mSecretName
    if ($m2m.Ok -and ([string]$m2m.Data.value -ceq $M2mClientSecret)) {
        Write-Host "  already current"
    } elseif ($m2m.Ok -or (Test-NotFound $m2m.Err)) {
        # A soft-deleted secret of that name blocks a new one with a Conflict.
        if (-not $m2m.Ok) {
            $gone = Invoke-VaultSecretRetryAuth -Vault $KeyVaultName -Name $M2mSecretName -Deleted
            if ($gone.Ok) {
                Write-Error "$M2mSecretName was deleted from $KeyVaultName but not purged, so it cannot be written. Recover it (az keyvault secret recover --vault-name $KeyVaultName --name $M2mSecretName) or purge it, then run setup again."
                exit 1
            }
        }
        $put = Set-VaultSecret -Vault $KeyVaultName -Name $M2mSecretName -Value $M2mClientSecret -ContentType "m2m-client-secret"
        Assert-Az "Storing $M2mSecretName in $KeyVaultName" $put | Out-Null
        Write-Host $(if ($m2m.Ok) { "  replaced (it differed from the Settings block)" } else { "  stored" })
    } else {
        Write-Error "Could not read $M2mSecretName from $KeyVaultName.`n$($m2m.Err)"
        exit 1
    }
}
}

# ── 10. Container Apps environment ───────────────────────────────────────────
# The job's logs go to a workspace of its own, which the workflow reads back so
# a run's output shows in the Actions log.
Write-Host ""
Write-Host "Container Apps environment: $JobEnvironment"
$ws = Invoke-Az monitor log-analytics workspace show --resource-group $SharedRg --workspace-name $LogWorkspace
if (-not $ws.Ok) {
    if (-not (Test-NotFound $ws.Err)) { Write-Error "Could not read workspace $LogWorkspace`n$($ws.Err)"; exit 1 }
    $ws = Invoke-Az monitor log-analytics workspace create --resource-group $SharedRg --workspace-name $LogWorkspace `
        --location $Location --retention-time 30 --tags @TagArgs
    Assert-Az "Creating Log Analytics workspace $LogWorkspace" $ws | Out-Null
    Write-Host "  + workspace $LogWorkspace created (30-day retention)"
} else {
    Write-Host "  = workspace $LogWorkspace exists"
}
$WorkspaceId         = $ws.Data.id
$WorkspaceCustomerId = $ws.Data.customerId

$cae = Invoke-Az containerapp env show --resource-group $SharedRg --name $JobEnvironment
if (-not $cae.Ok) {
    if (-not (Test-NotFound $cae.Err)) { Write-Error "Could not read $JobEnvironment`n$($cae.Err)"; exit 1 }
    $wsKeys = Assert-Az "Reading the key of $LogWorkspace" `
        (Invoke-Az monitor log-analytics workspace get-shared-keys --resource-group $SharedRg --workspace-name $LogWorkspace)
    Write-Host "  creating $JobEnvironment (a few minutes)..."
    Assert-Az "Creating Container Apps environment $JobEnvironment" `
        (Invoke-Az containerapp env create --resource-group $SharedRg --name $JobEnvironment --location $Location `
            --logs-destination log-analytics --logs-workspace-id $WorkspaceCustomerId `
            --logs-workspace-key $wsKeys.primarySharedKey --tags @TagArgs) | Out-Null
    Remove-Variable wsKeys -ErrorAction SilentlyContinue
    $cae = Invoke-Az containerapp env show --resource-group $SharedRg --name $JobEnvironment
    Assert-Az "Reading $JobEnvironment" $cae | Out-Null
    Write-Host "  + environment created"
} else {
    Write-Host "  = environment exists"
}
$EnvironmentId = $cae.Data.id

# ── 11. The certificate job ──────────────────────────────────────────────────
# Created or updated from one spec on every run, so the job always matches
# this script -- including the job script itself, which is carried in the
# job's environment rather than fetched at run time.
Write-Host ""
Write-Host "Certificate job: $JobName"
$jobScriptPath = Join-Path $RepoRoot "scripts/lets-encrypt-job.sh"
if (-not (Test-Path $jobScriptPath)) { Write-Error "scripts/lets-encrypt-job.sh not found in $RepoRoot -- Sync the repo from Settings."; exit 1 }
# LF only: a Windows checkout may have CRLF, which breaks bash in the job.
$jobScript = (Get-Content $jobScriptPath -Raw) -replace "`r`n", "`n"
$jobEnv = [ordered]@{
    AZURE_CLIENT_ID      = $id.Data.clientId
    TENANT_ID            = $TenantId
    SUBSCRIPTION_ID      = $SubscriptionId
    KEY_VAULT_NAME       = $KeyVaultName
    KEY_VAULT_ID         = $KeyVaultId
    APP_SECRET_NAME      = $AppSecretName
    GITHUB_REPO_NAME     = $GithubRepoName
    STATE_RESOURCE_GROUP = $SharedRg
    STATE_ACCOUNT        = $StateAccount
    STATE_CONTAINER      = $StateContainer
    STATE_KEY            = $StateKey
    # Empty: the job script's pinned release (1.17.1, the version that wrote the
    # certificate state). Set
    # TERRAFORM_VERSION before running setup only to move it deliberately.
    TERRAFORM_VERSION    = [string]$env:TERRAFORM_VERSION
    JOB_SCRIPT_B64       = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($jobScript))
}
$jobSpec = [ordered]@{
    location   = $Location
    tags       = $Tags
    identity   = @{ type = "UserAssigned"; userAssignedIdentities = @{ ($id.Data.id) = @{} } }
    properties = [ordered]@{
        environmentId = $EnvironmentId
        configuration = [ordered]@{
            triggerType           = "Schedule"
            replicaTimeout        = 3600
            replicaRetryLimit     = 0
            scheduleTriggerConfig = [ordered]@{ cronExpression = $JobCron; parallelism = 1; replicaCompletionCount = 1 }
        }
        template = @{
            containers = @(
                [ordered]@{
                    name      = "lets-encrypt"
                    image     = $JobImage
                    command   = @("/bin/bash", "-c")
                    args      = @('echo "$JOB_SCRIPT_B64" | base64 -d > /tmp/lets-encrypt-job.sh && exec bash /tmp/lets-encrypt-job.sh')
                    env       = @($jobEnv.GetEnumerator() | ForEach-Object { [ordered]@{ name = $_.Key; value = [string]$_.Value } })
                    resources = [ordered]@{ cpu = 0.5; memory = "1Gi" }
                }
            )
        }
    }
}
# JSON is valid YAML, which is what --yaml reads.
$jobSpecFile = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-job-$([guid]::NewGuid().ToString('N')).yaml"
try {
    ($jobSpec | ConvertTo-Json -Depth 12) | Set-Content $jobSpecFile -Encoding utf8
    $job = Invoke-Az containerapp job show --resource-group $SharedRg --name $JobName
    if ($job.Ok) {
        Assert-Az "Updating job $JobName" `
            (Invoke-Az containerapp job update --resource-group $SharedRg --name $JobName --yaml $jobSpecFile) | Out-Null
        Write-Host "  ~ updated (image $JobImage, schedule '$JobCron' UTC)"
    } elseif (Test-NotFound $job.Err) {
        Assert-Az "Creating job $JobName" `
            (Invoke-Az containerapp job create --resource-group $SharedRg --name $JobName --yaml $jobSpecFile) | Out-Null
        Write-Host "  + created (image $JobImage, schedule '$JobCron' UTC)"
    } else {
        Write-Error "Could not read job $JobName`n$($job.Err)"; exit 1
    }
} finally {
    Remove-Item $jobSpecFile -ErrorAction SilentlyContinue
}
$job = Invoke-Az containerapp job show --resource-group $SharedRg --name $JobName
Assert-Az "Reading job $JobName" $job | Out-Null
$JobId = $job.Data.id

# ── 12. The workflow's identity ──────────────────────────────────────────────
# What GitHub gets: a federated credential for this repo's main branch, on an
# identity that can start and stop this one job and read its logs. Nothing
# else -- not the certificates, the DNS zones or the state. Those stay with the
# job's own identity, inside Azure.
Write-Host ""
Write-Host "Workflow identity: $GithubIdentity"
$gi = Invoke-Az identity show --name $GithubIdentity --resource-group $SharedRg
if (-not $gi.Ok) {
    if (-not (Test-NotFound $gi.Err)) { Write-Error "Could not read identity $GithubIdentity`n$($gi.Err)"; exit 1 }
    $gi = Invoke-Az identity create --name $GithubIdentity --resource-group $SharedRg --location $Location --tags @TagArgs
    Assert-Az "Creating identity $GithubIdentity" $gi | Out-Null
    Write-Host "  + created"
} else {
    Write-Host "  = exists"
}

$subRepo = if ($GithubOwnerId -and $GithubRepoId) { "$GithubOrg@$GithubOwnerId/$GithubRepoName@$GithubRepoId" } else { "$GithubOrg/$GithubRepoName" }
$GithubSubject = "repo:${subRepo}:ref:refs/heads/main"
$ficName = "github-lets-encrypt"
$fic = Invoke-Az identity federated-credential show --identity-name $GithubIdentity --resource-group $SharedRg --name $ficName
if ($fic.Ok -and $fic.Data.subject -eq $GithubSubject) {
    Write-Host "  = federated credential for $GithubSubject"
} else {
    if (-not $fic.Ok -and -not (Test-NotFound $fic.Err)) { Write-Error "Could not read federated credential $ficName`n$($fic.Err)"; exit 1 }
    $verb = if ($fic.Ok) { "update" } else { "create" }
    Assert-Az "Setting federated credential $ficName" `
        (Invoke-Az identity federated-credential $verb --identity-name $GithubIdentity --resource-group $SharedRg --name $ficName `
            --issuer "https://token.actions.githubusercontent.com" --subject $GithubSubject --audiences "api://AzureADTokenExchange") | Out-Null
    Write-Host "  + federated credential for $GithubSubject"
}

# Start and stop this job and read its executions -- not change it. Changing
# the job would mean choosing what runs as the certificate identity.
$starterDef = Get-RoleDefinition $JobStarterRole "/subscriptions/$SubscriptionId"
if (-not $starterDef) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-jobstarter-role-$([guid]::NewGuid().ToString('N')).json"
    try {
        ([ordered]@{
            Name             = $JobStarterRole
            IsCustom         = $true
            Description      = "GitOps Manager: start and stop a Container Apps job and read its executions. Cannot change the job."
            Actions          = @(
                "Microsoft.App/jobs/read",
                "Microsoft.App/jobs/*/read",
                "Microsoft.App/jobs/start/action",
                "Microsoft.App/jobs/stop/action")
            NotActions       = @()
            DataActions      = @()
            NotDataActions   = @()
            AssignableScopes = @("/subscriptions/$SubscriptionId")
        } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
        Assert-Az "Creating role $JobStarterRole" (Invoke-Az role definition create --role-definition "@$tmp") | Out-Null
        Write-Host "  + role $JobStarterRole created"
        for ($i = 1; $i -le 12 -and -not $starterDef; $i++) {
            Start-Sleep -Seconds 10
            $starterDef = Get-RoleDefinition $JobStarterRole "/subscriptions/$SubscriptionId"
        }
        if (-not $starterDef) { Write-Error "Role $JobStarterRole was created but is not visible yet. Run this script again in a few minutes."; exit 1 }
    } finally {
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
}
Grant-Role $gi.Data.principalId "ServicePrincipal" $JobStarterRole $JobId "$GithubIdentity on $JobName"
Grant-Role $gi.Data.principalId "ServicePrincipal" "Log Analytics Reader" $WorkspaceId "$GithubIdentity on $LogWorkspace"

# Steps 12b and 12c use $RbacAdminRole and $normalise, which the ZONE_GRANTS
# block below defines: without ZONE_GRANTS they were undefined there. The same
# two values, set here only when that block will not run.
if (-not $zoneGrantsEnabled) {
    $RbacAdminRole = "Role Based Access Control Administrator"
    $normalise = { param($s) ([string]$s -replace '\s', '').ToLowerInvariant() }
}

# Opt-in: ZONE_GRANTS=1.
if ($zoneGrantsEnabled) {
# Let the workflow give the job its DNS-01 role on a zone added later, so a new
# zone in hosted-zones.json needs a workflow run rather than another setup run.
#
# "Role Based Access Control Administrator", held back by an ABAC condition to
# one thing: creating or removing assignments of $CertDnsRole, for
# $CertIdentity. Not another role, not another principal, not itself -- so
# the most the workflow can ever do is let the certificate job write TXT
# records in a zone. In each subscription that holds a zone, which is where
# $CertDnsRole is assignable; a zone in a NEW subscription still needs setup,
# to make the role assignable there first.
#
# Which zones that covers is decided by the repo: the workflow signs in from
# main only, and a push ruleset restricting hosted-zones.json to approvers is
# the gate on what reaches it.
$RbacAdminRole  = "Role Based Access Control Administrator"
$CertDnsRoleId  = [string]$roleDef.name    # the definition's GUID
$GithubPrincipalId = $gi.Data.principalId
$grantCondition = "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR " +
    "(@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$CertDnsRoleId} AND " +
    "@Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {$CertPrincipalId})) AND " +
    "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR " +
    "(@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$CertDnsRoleId} AND " +
    "@Resource[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {$CertPrincipalId}))"
$normalise = { param($s) ([string]$s -replace '\s', '').ToLowerInvariant() }

foreach ($sub in $zoneSubs) {
    $scope = "/subscriptions/$sub"
    $existing = Invoke-Az role assignment list --assignee-object-id $GithubPrincipalId --role $RbacAdminRole --scope $scope
    $atScope = @(@($existing.Data) | Where-Object { $_ -and $_.scope -eq $scope })
    if (@($atScope | Where-Object { (& $normalise $_.condition) -eq (& $normalise $grantCondition) }).Count -gt 0) {
        Write-Host "  = $GithubIdentity may grant $CertDnsRole to $CertIdentity in $scope"
        continue
    }
    # One from an earlier run with another condition -- the job identity or the
    # role was recreated -- would grant the wrong thing, or nothing. Ours, so
    # replaced rather than left beside the new one.
    foreach ($old in $atScope) {
        Assert-Az "Removing an outdated $RbacAdminRole assignment for $GithubIdentity in $scope" `
            (Invoke-Az role assignment delete --ids $old.id) | Out-Null
    }
    Assert-Az "Letting $GithubIdentity grant $CertDnsRole to $CertIdentity in $scope" `
        (Invoke-Az role assignment create --assignee-object-id $GithubPrincipalId --assignee-principal-type ServicePrincipal `
            --role $RbacAdminRole --scope $scope --condition $grantCondition --condition-version "2.0" `
            --description "GitOps Manager: the Let's Encrypt workflow may grant $CertDnsRole to $CertIdentity, and nothing else") | Out-Null
    Write-Host "  + $GithubIdentity may grant $CertDnsRole to $CertIdentity in $scope (nothing else)"
}
}

# ── 12b. The cluster identities workflow's identity ─────────────────────────
# Opt-in: CREATE_CLUSTER=1.
if ($createClusterEnabled) {
# bootstrap-cluster-identities.yml adds ONE missing workload identity to an
# AKS cluster (terraform/cluster-identities): a managed identity in $SharedRg, its
# federated credential, and its roles. This is the identity that run signs in
# as, from this repo's main branch only. What it may do:
#   - create managed identities and federated credentials in $SharedRg
#     (Managed Identity Contributor there, nowhere else)
#   - read the clusters (Reader on each AKS subscription: the OIDC issuer)
#   - its own state, in its own container $IdentitiesContainer
#   - assign four roles and no others: Key Vault Secrets User, DNS Zone
#     Contributor, Private DNS Zone Contributor and $NodePoolRole, to service
#     principals only (Role Based Access Control Administrator under an ABAC
#     condition). Never Owner, Contributor or User Access Administrator, so it
#     can never grant itself more.
Write-Host ""
Write-Host "Cluster identities workflow identity: $IdentitiesIdentity"
$ii = Invoke-Az identity show --name $IdentitiesIdentity --resource-group $SharedRg
if (-not $ii.Ok) {
    if (-not (Test-NotFound $ii.Err)) { Write-Error "Could not read identity $IdentitiesIdentity`n$($ii.Err)"; exit 1 }
    $ii = Invoke-Az identity create --name $IdentitiesIdentity --resource-group $SharedRg --location $Location --tags @TagArgs
    Assert-Az "Creating identity $IdentitiesIdentity" $ii | Out-Null
    Write-Host "  + created"
} else {
    Write-Host "  = exists"
}
$IdentitiesPrincipalId = $ii.Data.principalId

$ficName = "github-cluster-identities"
$fic = Invoke-Az identity federated-credential show --identity-name $IdentitiesIdentity --resource-group $SharedRg --name $ficName
if ($fic.Ok -and $fic.Data.subject -eq $GithubSubject) {
    Write-Host "  = federated credential for $GithubSubject"
} else {
    if (-not $fic.Ok -and -not (Test-NotFound $fic.Err)) { Write-Error "Could not read federated credential $ficName`n$($fic.Err)"; exit 1 }
    $verb = if ($fic.Ok) { "update" } else { "create" }
    Assert-Az "Setting federated credential $ficName" `
        (Invoke-Az identity federated-credential $verb --identity-name $IdentitiesIdentity --resource-group $SharedRg --name $ficName `
            --issuer "https://token.actions.githubusercontent.com" --subject $GithubSubject --audiences "api://AzureADTokenExchange") | Out-Null
    Write-Host "  + federated credential for $GithubSubject"
}

# Its own state container, in the same account (Entra ID access only).
$exists = Invoke-AzRetryAuth storage container exists --name $IdentitiesContainer --account-name $StateAccount --auth-mode login
if (-not ($exists.Ok -and $exists.Data.exists)) {
    Assert-Az "Creating container $IdentitiesContainer" (Invoke-AzRetryAuth storage container create --name $IdentitiesContainer `
        --account-name $StateAccount --auth-mode login) | Out-Null
    Write-Host "  + container $IdentitiesContainer created"
} else {
    Write-Host "  = container $IdentitiesContainer exists"
}
Grant-Role $IdentitiesPrincipalId "ServicePrincipal" "Storage Blob Data Contributor" `
    "$StateAccountId/blobServices/default/containers/$IdentitiesContainer" "$IdentitiesIdentity on $IdentitiesContainer"
Grant-Role $IdentitiesPrincipalId "ServicePrincipal" "Managed Identity Contributor" `
    "/subscriptions/$SubscriptionId/resourceGroups/$SharedRg" "$IdentitiesIdentity on $SharedRg"

# The node pool operator's role (components/aso): the agent pools of a cluster
# and nothing else about it -- not the cluster's own settings, not its
# credentials, not deleting it. subnets/join because a pool on a custom VNet
# names its subnet, which Azure checks against the caller. Created when
# missing; an existing definition is never changed, only made assignable in a
# subscription it is missing from.
$aksScopes = @($AksSubs | ForEach-Object { "/subscriptions/$_" })
$npDef = Get-RoleDefinition $NodePoolRole $aksScopes[0]
$tmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-nodepool-role-$([guid]::NewGuid().ToString('N')).json"
try {
    if (-not $npDef) {
        ([ordered]@{
            Name             = $NodePoolRole
            IsCustom         = $true
            Description      = "GitOps Manager: create, scale and delete one cluster's AKS node pools, from the CD repo through Azure Service Operator. Nothing else about the cluster."
            Actions          = @(
                "Microsoft.ContainerService/managedClusters/read",
                "Microsoft.ContainerService/managedClusters/agentPools/read",
                "Microsoft.ContainerService/managedClusters/agentPools/write",
                "Microsoft.ContainerService/managedClusters/agentPools/delete",
                "Microsoft.ContainerService/locations/operations/read",
                "Microsoft.ContainerService/locations/operationresults/read",
                "Microsoft.Network/virtualNetworks/subnets/read",
                "Microsoft.Network/virtualNetworks/subnets/join/action",
                "Microsoft.Resources/subscriptions/resourceGroups/read")
            NotActions       = @()
            DataActions      = @()
            NotDataActions   = @()
            AssignableScopes = $aksScopes
        } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
        Assert-Az "Creating role $NodePoolRole" (Invoke-Az role definition create --role-definition "@$tmp") | Out-Null
        Write-Host "  + role $NodePoolRole created, assignable in $($aksScopes -join ', ')"
        for ($i = 1; $i -le 12 -and -not $npDef; $i++) {
            Start-Sleep -Seconds 10
            $npDef = Get-RoleDefinition $NodePoolRole $aksScopes[0]
        }
        if (-not $npDef) { Write-Error "Role $NodePoolRole was created but is not visible yet. Run this script again in a few minutes."; exit 1 }
    } else {
        $have = @($npDef.assignableScopes)
        $add = @($aksScopes | Where-Object { $have -notcontains $_ })
        if ($add.Count -eq 0) {
            Write-Host "  = role $NodePoolRole exists"
        } else {
            $perm = @($npDef.permissions)[0]
            ([ordered]@{
                Id               = $npDef.name
                Name             = $npDef.roleName
                IsCustom         = $true
                Description      = $npDef.description
                Actions          = @($perm.actions)
                NotActions       = @($perm.notActions)
                DataActions      = @($perm.dataActions)
                NotDataActions   = @($perm.notDataActions)
                AssignableScopes = @($have + $add)
            } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
            Assert-Az "Adding $($add -join ', ') to where $NodePoolRole can be assigned" `
                (Invoke-Az role definition update --role-definition "@$tmp") | Out-Null
            Write-Host "  ~ $NodePoolRole now assignable in $($add -join ', ') as well (permissions unchanged)"
        }
    }
} finally {
    Remove-Item $tmp -ErrorAction SilentlyContinue
}

# REVIEW (9 Nov 2026, not run): the workload identity operator's role
# (components/azure-service-operator, core-stack tools/cd_identities.py):
# managed identities and their federated credentials, and nothing else -- no
# role assignments, so an identity it makes has no access until someone grants
# it. Created when missing, assignable in the AKS subscriptions; an existing
# definition is never changed.
$aiDef = Get-RoleDefinition $AppIdentityRole $aksScopes[0]
if (-not $aiDef) {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-appidentity-role-$([guid]::NewGuid().ToString('N')).json"
    try {
        ([ordered]@{
            Name             = $AppIdentityRole
            IsCustom         = $true
            Description      = "GitOps Manager: workload identities from the CD repo -- managed identities and their federated credentials, through Azure Service Operator. No role assignments."
            Actions          = @(
                "Microsoft.ManagedIdentity/userAssignedIdentities/read",
                "Microsoft.ManagedIdentity/userAssignedIdentities/write",
                "Microsoft.ManagedIdentity/userAssignedIdentities/delete",
                "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/read",
                "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/write",
                "Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete",
                "Microsoft.Resources/subscriptions/resourceGroups/read")
            NotActions       = @()
            DataActions      = @()
            NotDataActions   = @()
            AssignableScopes = $aksScopes
        } | ConvertTo-Json -Depth 4) | Set-Content $tmp -Encoding utf8
        Assert-Az "Creating role $AppIdentityRole" (Invoke-Az role definition create --role-definition "@$tmp") | Out-Null
        Write-Host "  + role $AppIdentityRole created, assignable in $($aksScopes -join ', ')"
        for ($i = 1; $i -le 12 -and -not $aiDef; $i++) {
            Start-Sleep -Seconds 10
            $aiDef = Get-RoleDefinition $AppIdentityRole $aksScopes[0]
        }
        if (-not $aiDef) { Write-Error "Role $AppIdentityRole was created but is not visible yet. Run this script again in a few minutes."; exit 1 }
    } finally {
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
} else {
    Write-Host "  = role $AppIdentityRole exists"
}

# The five roles it may assign, by definition GUID, looked up rather than
# written in.
$assignable = @()
foreach ($r in @("Key Vault Secrets User", "DNS Zone Contributor", "Private DNS Zone Contributor")) {
    $d = Get-RoleDefinition $r "/subscriptions/$SubscriptionId"
    if (-not $d) { Write-Error "Could not find the built-in role '$r'."; exit 1 }
    $assignable += [string]$d.name
}
$assignable += [string]$npDef.name
$assignable += [string]$aiDef.name
$guidList = ($assignable | ForEach-Object { $_ }) -join ', '
$idCondition = "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR " +
    "(@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$guidList} AND " +
    "@Request[Microsoft.Authorization/roleAssignments:PrincipalType] StringEqualsIgnoreCase 'ServicePrincipal')) AND " +
    "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR " +
    "(@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$guidList}))"

# Where: every AKS subscription, every subscription with a public zone, and
# the shared services one (the vault).
$idSubs = @(@($AksSubs) + @($zoneSubs) + @($SubscriptionId) | ForEach-Object { ([string]$_).ToLower() } | Sort-Object -Unique)
foreach ($sub in $idSubs) {
    $scope = "/subscriptions/$sub"
    if ($AksSubs -contains $sub) {
        Grant-Role $IdentitiesPrincipalId "ServicePrincipal" "Reader" $scope "$IdentitiesIdentity on $scope"
    }
    $existing = Invoke-Az role assignment list --assignee-object-id $IdentitiesPrincipalId --role $RbacAdminRole --scope $scope
    $atScope = @(@($existing.Data) | Where-Object { $_ -and $_.scope -eq $scope })
    if (@($atScope | Where-Object { (& $normalise $_.condition) -eq (& $normalise $idCondition) }).Count -gt 0) {
        Write-Host "  = $IdentitiesIdentity may assign the four identity roles in $scope"
        continue
    }
    foreach ($old in $atScope) {
        Assert-Az "Removing an outdated $RbacAdminRole assignment for $IdentitiesIdentity in $scope" `
            (Invoke-Az role assignment delete --ids $old.id) | Out-Null
    }
    Assert-Az "Letting $IdentitiesIdentity assign the four identity roles in $scope" `
        (Invoke-Az role assignment create --assignee-object-id $IdentitiesPrincipalId --assignee-principal-type ServicePrincipal `
            --role $RbacAdminRole --scope $scope --condition $idCondition --condition-version "2.0" `
            --description "GitOps Manager: the cluster identities workflow may assign Key Vault Secrets User, DNS Zone Contributor, Private DNS Zone Contributor and $NodePoolRole to service principals, and nothing else") | Out-Null
    Write-Host "  + $IdentitiesIdentity may assign the four identity roles in $scope (nothing else)"
}

# It writes the aso identity's client ID to the vault for the operator's settings.
# Write only: Key Vault Secrets Officer would let it read every secret there.
$VaultWriterRole = "AKSManagerVaultEntryWriter"
$writerDef = Get-RoleDefinition $VaultWriterRole "/subscriptions/$SubscriptionId"
if (-not $writerDef) {
    $writerTmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-vault-writer-role-$([guid]::NewGuid().ToString('N')).json"
    try {
        ([ordered]@{
            Name             = $VaultWriterRole
            IsCustom         = $true
            Description      = "GitOps Manager: write secrets in a Key Vault, and never read their values."
            Actions          = @()
            NotActions       = @()
            DataActions      = @("Microsoft.KeyVault/vaults/secrets/setSecret/action")
            NotDataActions   = @()
            AssignableScopes = @("/subscriptions/$SubscriptionId")
        } | ConvertTo-Json -Depth 4) | Set-Content $writerTmp -Encoding utf8
        Assert-Az "Creating role $VaultWriterRole" (Invoke-Az role definition create --role-definition "@$writerTmp") | Out-Null
        Write-Host "  + role $VaultWriterRole created"
    } finally {
        Remove-Item $writerTmp -ErrorAction SilentlyContinue
    }
}
Grant-Role $IdentitiesPrincipalId "ServicePrincipal" $VaultWriterRole $KeyVaultId $IdentitiesIdentity
}

# ── 12c. GitOps Manager's runners: their identity, and the job that installs them
# Opt-in: RUNNERS=1.
if ($runnersEnabled) {
# The runners (core-stack's terraform/runners-azure, synced here as runners/) are
# applied by the runners job, job-aksmanager-runners, started from the
# "Install GitOps Manager runners" workflow (.github/workflows/runners.yml):
# the Azure counterpart of the runner step in eksmanager-bootstrap's pipeline.
# Modelled on AWS, where that pipeline creates nothing that grants: the
# runners run as an identity this script makes and grants once, here, as the
# AWS runners run as the agent role; the job only builds the runners' apps and
# attaches that identity. Two identities, and what each gets is in
# runner-roles.json (read below; nothing else is granted):
#   $RunnersIdentity (the runners) -- every workflow on the gom-azure-* runners
#     runs as it: the create, secrets, cluster actions. It may also assign a
#     fixed list of roles, under an ABAC condition.
#   $RunnersJobIdentity (the job) -- installs the runners; no role assignments
#     of any kind.
# The organisation's App secret exists once the GitHub App is installed from
# Settings; until then the job is made but cannot read it, and says so: re-run
# this script after installing the App.
$RunnersRg            = "rg-aksmanager-runners"
$RunnersIdentity      = "id-aksmanager-runners"
$RunnersJobIdentity   = "id-aksmanager-runners-job"
$RunnersJobName       = "job-aksmanager-runners"
$RunnersContainer     = "tfstate-runners"
$RunnersEnvironmentId = ([string]$env:RUNNERS_ENVIRONMENT_ID).Trim()
$ArcSecretName        = "global-arc-global-arc-runner-$($GithubOrg.ToLower())"
$ArcKeySecretName     = "$ArcSecretName-key"

Write-Host ""
Write-Host "GitOps Manager runners: $RunnersRg, $RunnersIdentity, $RunnersJobName"
$g = Invoke-Az group show --name $RunnersRg
if ($g.Ok) {
    Write-Host "  = $RunnersRg"
    Add-TagsIfUnowned $g.Data.id $g.Data.tags
} else {
    if (-not (Test-NotFound $g.Err)) { Write-Error "Could not read resource group $RunnersRg`n$($g.Err)"; exit 1 }
    $c = Assert-Az "Creating resource group $RunnersRg" (Invoke-Az group create --name $RunnersRg --location $Location)
    Add-TagsIfUnowned $c.id $null
    Write-Host "  + $RunnersRg created in $Location"
}
$RunnersRgId = "/subscriptions/$SubscriptionId/resourceGroups/$RunnersRg"

$identities = @{}
foreach ($name in @($RunnersIdentity, $RunnersJobIdentity)) {
    $x = Invoke-Az identity show --name $name --resource-group $RunnersRg
    if (-not $x.Ok) {
        if (-not (Test-NotFound $x.Err)) { Write-Error "Could not read identity $name`n$($x.Err)"; exit 1 }
        $x = Invoke-Az identity create --name $name --resource-group $RunnersRg --location $Location --tags @TagArgs
        Assert-Az "Creating identity $name" $x | Out-Null
        Write-Host "  + $name created"
    } else {
        Write-Host "  = $name exists"
    }
    $identities[$name] = $x.Data
}
$RunnersPrincipalId = $identities[$RunnersIdentity].principalId
$RunnersJobPrincipalId = $identities[$RunnersJobIdentity].principalId

# What both identities get is runner-roles.json: setup grants what is listed
# there and nothing else, so the file is the one place to see it.
$runnerRolesPath = Join-Path $RepoRoot "runner-roles.json"
if (-not (Test-Path $runnerRolesPath)) { Write-Error "runner-roles.json not found in $RepoRoot -- Sync the repo from Settings."; exit 1 }
try { $RunnerRoles = Get-Content $runnerRolesPath -Raw | ConvertFrom-Json } catch { Write-Error "runner-roles.json is not valid JSON: $_"; exit 1 }
# Never granted straight from the file: RBAC Administrator only through
# may_assign, under its condition.
$neverGranted = @("Owner", "User Access Administrator", "Role Based Access Control Administrator")

$AcrId = ""
if ($AcrName) {
    $AcrId = (Assert-Az "Reading $AcrName" (Invoke-Az acr show --name $AcrName --resource-group $AcrRg)).id
}
if (-not $RunnersEnvironmentId) {
    Write-Warning "RUNNERS_ENVIRONMENT_ID is not set (the cluster monitor's Container Apps environment, terraform/cluster-monitor-azure's output container_app_environment_id). The runners job will not apply until it is: set it and run this script again."
}

$exists = Invoke-AzRetryAuth storage container exists --name $RunnersContainer --account-name $StateAccount --auth-mode login
if (-not ($exists.Ok -and $exists.Data.exists)) {
    Assert-Az "Creating container $RunnersContainer" (Invoke-AzRetryAuth storage container create --name $RunnersContainer `
        --account-name $StateAccount --auth-mode login) | Out-Null
    Write-Host "  + container $RunnersContainer created"
} else {
    Write-Host "  = container $RunnersContainer exists"
}

# The organisation's App secret and the key's copy, granted on each secret
# (secret:arc-app, secret:arc-app-key) once the App is installed.
$arcPresent = $false
$arc = Invoke-VaultSecretRetryAuth -Vault $KeyVaultName -Name $ArcSecretName
if ($arc.Ok) {
    $arcPresent = $true
    $key = Invoke-VaultSecretRetryAuth -Vault $KeyVaultName -Name $ArcKeySecretName
    if (-not $key.Ok) {
        if ($key.Err -notmatch 'SecretNotFound') { Write-Error "Could not read $ArcKeySecretName`n$($key.Err)"; exit 1 }
        Assert-Az "Creating $ArcKeySecretName (empty until the runners job writes it)" `
            (Set-VaultSecret -Vault $KeyVaultName -Name $ArcKeySecretName -Value "pending: written by $RunnersJobName" -ContentType "text/plain") | Out-Null
        Write-Host "  + $ArcKeySecretName created, empty until the runners job writes it"
    }
} elseif ($arc.Err -match 'SecretNotFound') {
    Write-Warning "$ArcSecretName is not in $KeyVaultName yet: install the ARC GitHub App from Settings, then run this script again so the runners job may read it."
} else {
    Write-Error "Could not read $ArcSecretName`n$($arc.Err)"; exit 1
}

# runner-roles.json's scope names. Nothing returned = not set up yet: skipped.
function Resolve-RunnerScope([string] $Token) {
    switch ($Token) {
        "aks-subscriptions"          { return @($AksSubs | ForEach-Object { "/subscriptions/$_" }) }
        "identity-subscriptions"     { return @($idSubs | ForEach-Object { "/subscriptions/$_" }) }
        "shared-resource-group"      { return "/subscriptions/$SubscriptionId/resourceGroups/$SharedRg" }
        "key-vault"                  { return $KeyVaultId }
        "identities-state-container" { return "$StateAccountId/blobServices/default/containers/$IdentitiesContainer" }
        "container-registry"         { if ($AcrId) { return $AcrId }; return }
        "runners-resource-group"     { return $RunnersRgId }
        "runners-identity"           { return [string]$identities[$RunnersIdentity].id }
        "runners-environment"        { if ($RunnersEnvironmentId) { return $RunnersEnvironmentId }; return }
        "runners-state-container"    { return "$StateAccountId/blobServices/default/containers/$RunnersContainer" }
        "secret:bootstrap-app"       { return "$KeyVaultId/secrets/$AppSecretName" }
        "secret:arc-app"             { if ($arcPresent) { return "$KeyVaultId/secrets/$ArcSecretName" }; return }
        "secret:arc-app-key"         { if ($arcPresent) { return "$KeyVaultId/secrets/$ArcKeySecretName" }; return }
        default { Write-Error "runner-roles.json: unknown scope '$Token'."; exit 1 }
    }
}

foreach ($set in @(
        @{ Def = $RunnerRoles.runners;     Principal = $RunnersPrincipalId;    Name = $RunnersIdentity },
        @{ Def = $RunnerRoles.runners_job; Principal = $RunnersJobPrincipalId; Name = $RunnersJobIdentity })) {
    if ($set.Def.identity -ne $set.Name) {
        Write-Error "runner-roles.json names '$($set.Def.identity)' where '$($set.Name)' was expected."; exit 1
    }
    foreach ($g in @($set.Def.grants)) {
        if ($neverGranted -contains $g.role) { Write-Error "runner-roles.json: '$($g.role)' is never granted to the runners."; exit 1 }
        $scopes = @(Resolve-RunnerScope $g.scope)
        if ($scopes.Count -eq 0) { Write-Host "  - $($set.Name): '$($g.role)' on $($g.scope) skipped (not set up yet)"; continue }
        foreach ($sc in $scopes) { Grant-Role $set.Principal "ServicePrincipal" $g.role $sc "$($set.Name) on $sc" }
    }
}

# Role Based Access Control Administrator, limited by an ABAC condition to
# may_assign's roles, assigned to service principals. Never Owner, User Access
# Administrator, RBAC Administrator or Contributor (dropped from the control
# plane 12 Nov 2026). A setup run replaces an older assignment whose condition
# differs.
$ma = $RunnerRoles.runners.may_assign
if ($ma.role -ne $RbacAdminRole -or $ma.principal_type -ne "ServicePrincipal") {
    Write-Error "runner-roles.json: may_assign must be '$RbacAdminRole' for 'ServicePrincipal'."; exit 1
}
$runnerAssignable = @()
foreach ($r in @($ma.roles)) {
    if (($neverGranted + @("Contributor")) -contains $r) { Write-Error "runner-roles.json: the runners may never assign '$r'."; exit 1 }
    $d = Get-RoleDefinition $r "/subscriptions/$SubscriptionId"
    if (-not $d) { Write-Error "runner-roles.json: could not find the role '$r'."; exit 1 }
    $runnerAssignable += [string]$d.name
}
$runnerGuids = ($runnerAssignable | Sort-Object -Unique) -join ', '
$runnerCondition = "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR " +
    "(@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$runnerGuids} AND " +
    "@Request[Microsoft.Authorization/roleAssignments:PrincipalType] StringEqualsIgnoreCase 'ServicePrincipal')) AND " +
    "((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR " +
    "(@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {$runnerGuids}))"
$maDescription = "GitOps Manager: the runners may assign $(@($ma.roles) -join ', ') to service principals, and nothing else (runner-roles.json)"
foreach ($scope in @(Resolve-RunnerScope $ma.scope)) {
    $existing = Invoke-Az role assignment list --assignee-object-id $RunnersPrincipalId --role $RbacAdminRole --scope $scope
    $atScope = @(@($existing.Data) | Where-Object { $_ -and $_.scope -eq $scope })
    if (@($atScope | Where-Object { (& $normalise $_.condition) -eq (& $normalise $runnerCondition) }).Count -gt 0) {
        Write-Host "  = $RunnersIdentity may assign the runners' roles in $scope"
        continue
    }
    foreach ($old in $atScope) {
        Assert-Az "Removing an outdated $RbacAdminRole assignment for $RunnersIdentity in $scope" `
            (Invoke-Az role assignment delete --ids $old.id) | Out-Null
    }
    Assert-Az "Letting $RunnersIdentity assign the runners' roles in $scope" `
        (Invoke-Az role assignment create --assignee-object-id $RunnersPrincipalId --assignee-principal-type ServicePrincipal `
            --role $RbacAdminRole --scope $scope --condition $runnerCondition --condition-version "2.0" `
            --description $maDescription) | Out-Null
    Write-Host "  + $RunnersIdentity may assign the runners' roles in $scope (nothing else)"
}

# The job, beside the certificate job in $SharedRg (out of the job identity's
# reach), started by hand only: the workflow, or az containerapp job start.
$runnersScriptPath = Join-Path $RepoRoot "scripts/runners-job.sh"
if (-not (Test-Path $runnersScriptPath)) { Write-Error "scripts/runners-job.sh not found in $RepoRoot -- Sync the repo from Settings."; exit 1 }
$runnersScript = (Get-Content $runnersScriptPath -Raw) -replace "`r`n", "`n"
$runnersEnv = [ordered]@{
    AZURE_CLIENT_ID      = $identities[$RunnersJobIdentity].clientId
    TENANT_ID            = $TenantId
    SUBSCRIPTION_ID      = $SubscriptionId
    KEY_VAULT_NAME       = $KeyVaultName
    APP_SECRET_NAME      = $AppSecretName
    GITHUB_REPO_NAME     = $GithubRepoName
    STATE_RESOURCE_GROUP = $SharedRg
    STATE_ACCOUNT        = $StateAccount
    STATE_CONTAINER      = $RunnersContainer
    STATE_KEY            = "runners.tfstate"
    # SaaS: the runners sign in to the GUI with these (the Settings block).
    M2M_CLIENT_ID        = [string]$env:EKSMANAGER_CLIENT_ID
    M2M_COGNITO_URL      = [string]$env:EKSMANAGER_COGNITO_URL
    SERVER_URL           = [string]$env:EKSMANAGER_API_URL
    # Pinned, like the AWS builds: the runners' state is new.
    TERRAFORM_VERSION    = "1.17.1"
    PLAN_ONLY            = [string]$env:PLAN_ONLY
    JOB_SCRIPT_B64       = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($runnersScript))
}
$runnersSpec = [ordered]@{
    location   = $Location
    tags       = $Tags
    identity   = @{ type = "UserAssigned"; userAssignedIdentities = @{ ($identities[$RunnersJobIdentity].id) = @{} } }
    properties = [ordered]@{
        environmentId = $EnvironmentId
        configuration = [ordered]@{
            triggerType         = "Manual"
            replicaTimeout      = 2700
            replicaRetryLimit   = 0
            manualTriggerConfig = [ordered]@{ parallelism = 1; replicaCompletionCount = 1 }
        }
        template = @{
            containers = @(
                [ordered]@{
                    name      = "runners"
                    image     = $JobImage
                    command   = @("/bin/bash", "-c")
                    args      = @('echo "$JOB_SCRIPT_B64" | base64 -d > /tmp/runners-job.sh && exec bash /tmp/runners-job.sh')
                    env       = @($runnersEnv.GetEnumerator() | ForEach-Object { [ordered]@{ name = $_.Key; value = [string]$_.Value } })
                    resources = [ordered]@{ cpu = 0.5; memory = "1Gi" }
                }
            )
        }
    }
}
# az rest PUT, as the certificate job (step 11 says why).
$show = Invoke-Az containerapp job show --resource-group $SharedRg --name $RunnersJobName
if (-not $show.Ok -and -not (Test-NotFound $show.Err)) { Write-Error "Could not read job $RunnersJobName`n$($show.Err)"; exit 1 }
$runnersExisted = $show.Ok
$runnersUri = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$SharedRg/providers/Microsoft.App/jobs/${RunnersJobName}?api-version=2024-03-01"
$runnersSpecFile = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-runners-job-$([guid]::NewGuid().ToString('N')).json"
try {
    ($runnersSpec | ConvertTo-Json -Depth 12) | Set-Content $runnersSpecFile -Encoding utf8
    Assert-Az "$(if ($runnersExisted) { 'Updating' } else { 'Creating' }) job $RunnersJobName" `
        (Invoke-Az rest --method put --uri $runnersUri --body "@$runnersSpecFile" --headers "Content-Type=application/json") | Out-Null
} finally {
    Remove-Item $runnersSpecFile -ErrorAction SilentlyContinue
}
$runnersState = ""
for ($i = 1; $i -le 40; $i++) {
    $rj = Invoke-Az containerapp job show --resource-group $SharedRg --name $RunnersJobName
    $runnersState = if ($rj.Ok) { [string]$rj.Data.properties.provisioningState } else { "" }
    if ($runnersState -in @("Succeeded", "Failed", "Canceled")) { break }
    Start-Sleep -Seconds 6
}
if ($runnersState -ne "Succeeded") {
    Write-Error "Job $RunnersJobName did not finish provisioning (state '$runnersState'). The reason is in the activity log of $SharedRg.`n$($rj.Err)"
    exit 1
}
Write-Host "  $(if ($runnersExisted) { '~ updated' } else { '+ created' }) job $RunnersJobName (started by hand only)"
# The workflow's identity may start it, as it may the certificate job.
Grant-Role $gi.Data.principalId "ServicePrincipal" $JobStarterRole $rj.Data.id "$GithubIdentity on $RunnersJobName"
}

# ── 12d. The environment workflows: network and DNS from nothing ─────────────
# Opt-in: ENVIRONMENTS=1.
if ($environmentsEnabled) {
# environment-network.yml and environment-dns.yml make, per environment
# (environments/<env>.json), what a cluster create needs to exist first: the
# VNet with its node subnet and a NAT gateway; the public and private DNS
# zones (terraform/environment/). They run on GitHub's runners -- GitOps
# Manager's own may live inside the network being made.
#
# Kept apart: each workflow has an identity of its own, which nothing else
# signs in as, and which holds
#   - one custom role, with only the actions its Terraform unit and its az
#     steps use, on each AKS subscription (the resource groups are made by the
#     run, so there is nothing narrower to assign it on beforehand). No role
#     assignments, no deleting resource groups, no compute, vault or storage;
#   - its own state container, and no other (never the certificate state's,
#     the clusters', or the other workflow's).
# The network run cannot touch a DNS zone, and the DNS run cannot touch a
# network beyond linking its private zone to one.
#
# What may sign in as each: a GitHub environment of the same name as the
# workflow. The federated credential's subject is the environment, not a
# branch, and a sign-in through an environment is not tied to a branch -- so
# the two environments are made here and restricted to the main branch (a
# custom deployment branch policy with the one entry, main). The workflows
# check the branch again themselves. Changing an environment's settings takes
# repo admin rights, which is why this step uses your own gh login and not the
# bootstrap App.
#
# $GithubIdentity (the Let's Encrypt workflow's) gets nothing here.
# An environment in another subscription: add it to AKS_SUBSCRIPTIONS and run
# this script again.
$envScopes = @($AksSubs | ForEach-Object { "/subscriptions/$_" })
$envUnits = [ordered]@{
    network = @{
        IdentityName      = "id-aksmanager-env-network"
        GithubEnvironment = "environment-network"
        Container         = "tfstate-environment-network"
        Role              = "AKSManagerEnvironmentNetworkOperator"
        Description       = "GitOps Manager: an environment's network -- a virtual network with its subnets, a NAT gateway and its public IP address -- and creating resource groups. Nothing else; no role assignments."
        Actions           = @(
            "Microsoft.Resources/subscriptions/resourceGroups/read",
            "Microsoft.Resources/subscriptions/resourceGroups/write",
            "Microsoft.Network/virtualNetworks/read",
            "Microsoft.Network/virtualNetworks/write",
            "Microsoft.Network/virtualNetworks/delete",
            "Microsoft.Network/virtualNetworks/subnets/read",
            "Microsoft.Network/virtualNetworks/subnets/write",
            "Microsoft.Network/virtualNetworks/subnets/delete",
            "Microsoft.Network/virtualNetworks/subnets/join/action",
            "Microsoft.Network/natGateways/read",
            "Microsoft.Network/natGateways/write",
            "Microsoft.Network/natGateways/delete",
            "Microsoft.Network/natGateways/join/action",
            "Microsoft.Network/publicIPAddresses/read",
            "Microsoft.Network/publicIPAddresses/write",
            "Microsoft.Network/publicIPAddresses/delete",
            "Microsoft.Network/publicIPAddresses/join/action",
            "Microsoft.Network/locations/operations/read",
            "Microsoft.Network/locations/operationResults/read")
    }
    dns = @{
        IdentityName      = "id-aksmanager-env-dns"
        GithubEnvironment = "environment-dns"
        Container         = "tfstate-environment-dns"
        Role              = "AKSManagerEnvironmentDnsOperator"
        Description       = "GitOps Manager: an environment's DNS zones -- a public zone, a private zone and its virtual network link -- reading their record sets, and creating resource groups. Nothing else; no records written, no role assignments."
        Actions           = @(
            "Microsoft.Resources/subscriptions/resourceGroups/read",
            "Microsoft.Resources/subscriptions/resourceGroups/write",
            "Microsoft.Network/dnsZones/read",
            "Microsoft.Network/dnsZones/write",
            "Microsoft.Network/dnsZones/delete",
            "Microsoft.Network/dnsZones/all/read",
            "Microsoft.Network/dnsZones/recordsets/read",
            "Microsoft.Network/dnsZones/NS/read",
            "Microsoft.Network/dnsZones/SOA/read",
            "Microsoft.Network/privateDnsZones/read",
            "Microsoft.Network/privateDnsZones/write",
            "Microsoft.Network/privateDnsZones/delete",
            "Microsoft.Network/privateDnsZones/ALL/read",
            "Microsoft.Network/privateDnsZones/recordsets/read",
            "Microsoft.Network/privateDnsZones/SOA/read",
            "Microsoft.Network/privateDnsZones/virtualNetworkLinks/read",
            "Microsoft.Network/privateDnsZones/virtualNetworkLinks/write",
            "Microsoft.Network/privateDnsZones/virtualNetworkLinks/delete",
            "Microsoft.Network/privateDnsOperationResults/read",
            "Microsoft.Network/privateDnsOperationStatuses/read",
            "Microsoft.Network/virtualNetworks/join/action")
    }
}

# gh with JSON output parsed, in the shape of Invoke-Az. Never throws.
function Invoke-Gh {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]] $GhArgs)
    $errFile = [System.IO.Path]::GetTempFileName()
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $out = & gh @GhArgs 2>$errFile
        $rc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $err = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
    Remove-Item $errFile -Force -ErrorAction SilentlyContinue
    $data = $null
    if ($rc -eq 0 -and $out) {
        try { $data = ($out -join "`n") | ConvertFrom-Json } catch { $data = $out }
    }
    return @{ Ok = ($rc -eq 0); Data = $data; Err = ("$err").Trim() }
}

# A custom role, as $NodePoolRole in step 12b: created when missing; an
# existing definition is never changed, only made assignable in a subscription
# it is missing from.
function Set-EnvironmentRole([string] $Name, [string] $Description, [string[]] $Actions) {
    $def = Get-RoleDefinition $Name $envScopes[0]
    $roleTmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-environment-role-$([guid]::NewGuid().ToString('N')).json"
    try {
        if (-not $def) {
            ([ordered]@{
                Name             = $Name
                IsCustom         = $true
                Description      = $Description
                Actions          = $Actions
                NotActions       = @()
                DataActions      = @()
                NotDataActions   = @()
                AssignableScopes = $envScopes
            } | ConvertTo-Json -Depth 4) | Set-Content $roleTmp -Encoding utf8
            Assert-Az "Creating role $Name" (Invoke-Az role definition create --role-definition "@$roleTmp") | Out-Null
            Write-Host "  + role $Name created, assignable in $($envScopes -join ', ')"
            for ($i = 1; $i -le 12 -and -not $def; $i++) {
                Start-Sleep -Seconds 10
                $def = Get-RoleDefinition $Name $envScopes[0]
            }
            if (-not $def) { Write-Error "Role $Name was created but is not visible yet. Run this script again in a few minutes."; exit 1 }
        } else {
            $have = @($def.assignableScopes)
            $add = @($envScopes | Where-Object { $have -notcontains $_ })
            if ($add.Count -eq 0) {
                Write-Host "  = role $Name exists"
            } else {
                $perm = @($def.permissions)[0]
                ([ordered]@{
                    Id               = $def.name
                    Name             = $def.roleName
                    IsCustom         = $true
                    Description      = $def.description
                    Actions          = @($perm.actions)
                    NotActions       = @($perm.notActions)
                    DataActions      = @($perm.dataActions)
                    NotDataActions   = @($perm.notDataActions)
                    AssignableScopes = @($have + $add)
                } | ConvertTo-Json -Depth 4) | Set-Content $roleTmp -Encoding utf8
                Assert-Az "Adding $($add -join ', ') to where $Name can be assigned" `
                    (Invoke-Az role definition update --role-definition "@$roleTmp") | Out-Null
                Write-Host "  ~ $Name now assignable in $($add -join ', ') as well (permissions unchanged)"
            }
        }
    } finally {
        Remove-Item $roleTmp -ErrorAction SilentlyContinue
    }
}

# The runs register nothing themselves (resource_provider_registrations =
# "none"): Microsoft.Network in each AKS subscription, as step 2 does for the
# shared services one.
Write-Host ""
Write-Host "Environment workflows"
foreach ($s in $AksSubs) {
    $state = Invoke-Az provider show --namespace Microsoft.Network --subscription $s --query registrationState
    if ($state.Ok -and $state.Data -eq "Registered") { Write-Host "  = Microsoft.Network in $s"; continue }
    Assert-Az "Registering Microsoft.Network in $s" (Invoke-Az provider register --namespace Microsoft.Network --subscription $s --wait) | Out-Null
    Write-Host "  + Microsoft.Network registered in $s"
}

foreach ($unit in @($envUnits.Keys)) {
    $u = $envUnits[$unit]
    Write-Host ""
    Write-Host "Environment workflow ($unit): $($u.IdentityName), $($u.Role), $($u.Container), GitHub environment $($u.GithubEnvironment)"

    # Its identity.
    $envId = Invoke-Az identity show --name $u.IdentityName --resource-group $SharedRg
    if (-not $envId.Ok) {
        if (-not (Test-NotFound $envId.Err)) { Write-Error "Could not read identity $($u.IdentityName)`n$($envId.Err)"; exit 1 }
        $envId = Invoke-Az identity create --name $u.IdentityName --resource-group $SharedRg --location $Location --tags @TagArgs
        Assert-Az "Creating identity $($u.IdentityName)" $envId | Out-Null
        Write-Host "  + created"
    } else {
        Write-Host "  = exists"
    }
    $u.Identity = $envId.Data

    # Trusted for its GitHub environment only: one federated credential.
    $envSubject = "repo:${subRepo}:environment:$($u.GithubEnvironment)"
    $envFicName = "github-$($u.GithubEnvironment)"
    $envFic = Invoke-Az identity federated-credential show --identity-name $u.IdentityName --resource-group $SharedRg --name $envFicName
    if ($envFic.Ok -and $envFic.Data.subject -eq $envSubject) {
        Write-Host "  = federated credential for $envSubject"
    } else {
        if (-not $envFic.Ok -and -not (Test-NotFound $envFic.Err)) { Write-Error "Could not read federated credential $envFicName`n$($envFic.Err)"; exit 1 }
        $verb = if ($envFic.Ok) { "update" } else { "create" }
        Assert-Az "Setting federated credential $envFicName" `
            (Invoke-Az identity federated-credential $verb --identity-name $u.IdentityName --resource-group $SharedRg --name $envFicName `
                --issuer "https://token.actions.githubusercontent.com" --subject $envSubject --audiences "api://AzureADTokenExchange") | Out-Null
        Write-Host "  + federated credential for $envSubject"
    }

    # The GitHub environment, restricted to main. An environment that already
    # has the custom branch policy on is not written again (a PUT would reset
    # reviewers or a wait timer somebody added).
    $envApi = "repos/$GithubOrg/$GithubRepoName/environments/$($u.GithubEnvironment)"
    $ghEnv = Invoke-Gh api $envApi
    if (-not $ghEnv.Ok -and $ghEnv.Err -notmatch 'HTTP 404') {
        Write-Error "Could not read the GitHub environment $($u.GithubEnvironment) of $GithubOrg/$GithubRepoName (gh auth login, as a repo admin).`n$($ghEnv.Err)"
        exit 1
    }
    $branchPolicy = if ($ghEnv.Ok) { $ghEnv.Data.deployment_branch_policy } else { $null }
    if ($branchPolicy -and $branchPolicy.custom_branch_policies -eq $true -and $branchPolicy.protected_branches -eq $false) {
        Write-Host "  = GitHub environment $($u.GithubEnvironment) (selected branches only)"
    } else {
        $ghTmp = Join-Path ([IO.Path]::GetTempPath()) "aksmanager-github-environment-$([guid]::NewGuid().ToString('N')).json"
        try {
            (@{ deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } } |
                ConvertTo-Json -Depth 4) | Set-Content $ghTmp -Encoding utf8
            Assert-Az "$(if ($ghEnv.Ok) { 'Restricting' } else { 'Creating' }) the GitHub environment $($u.GithubEnvironment) (needs repo admin rights)" `
                (Invoke-Gh api --method PUT $envApi --input $ghTmp) | Out-Null
        } finally {
            Remove-Item $ghTmp -ErrorAction SilentlyContinue
        }
        Write-Host "  + GitHub environment $($u.GithubEnvironment) $(if ($ghEnv.Ok) { 'restricted to selected branches' } else { 'created (selected branches only)' })"
    }
    # Exactly one branch may deploy to it: main. Any other entry is removed --
    # it would let that branch sign in as this identity.
    $policies = Assert-Az "Reading the branch policies of $($u.GithubEnvironment)" (Invoke-Gh api "$envApi/deployment-branch-policies")
    $entries = @($policies.branch_policies | Where-Object { $_ })
    foreach ($other in @($entries | Where-Object { $_.name -cne "main" })) {
        Assert-Az "Removing the branch policy '$($other.name)' from $($u.GithubEnvironment)" `
            (Invoke-Gh api --method DELETE "$envApi/deployment-branch-policies/$($other.id)") | Out-Null
        Write-Host "  - branch policy '$($other.name)' removed from $($u.GithubEnvironment)"
    }
    if (@($entries | Where-Object { $_.name -ceq "main" }).Count -gt 0) {
        Write-Host "  = $($u.GithubEnvironment) deploys from main only"
    } else {
        Assert-Az "Restricting $($u.GithubEnvironment) to main" `
            (Invoke-Gh api --method POST "$envApi/deployment-branch-policies" -f name=main -f type=branch) | Out-Null
        Write-Host "  + $($u.GithubEnvironment) deploys from main only"
    }

    # Its own state container, in the same account (Entra ID access only).
    $envExists = Invoke-AzRetryAuth storage container exists --name $u.Container --account-name $StateAccount --auth-mode login
    if (-not ($envExists.Ok -and $envExists.Data.exists)) {
        Assert-Az "Creating container $($u.Container)" (Invoke-AzRetryAuth storage container create --name $u.Container `
            --account-name $StateAccount --auth-mode login) | Out-Null
        Write-Host "  + container $($u.Container) created"
    } else {
        Write-Host "  = container $($u.Container) exists"
    }
    Grant-Role $u.Identity.principalId "ServicePrincipal" "Storage Blob Data Contributor" `
        "$StateAccountId/blobServices/default/containers/$($u.Container)" "$($u.IdentityName) on $($u.Container)"

    # Its role, on each AKS subscription.
    Set-EnvironmentRole $u.Role $u.Description $u.Actions
    foreach ($scope in $envScopes) {
        Grant-Role $u.Identity.principalId "ServicePrincipal" $u.Role $scope "$($u.IdentityName) on $scope"
    }
}
}

# ── 13. pinned.auto.tfvars.json in the private repo ──────────────────────────
# Settings -> Terraform -> Reload reads it, and the workflow takes the job,
# the identity and the workspace from it -- no repository variables to set.
Write-Host ""
Write-Host "GitHub: pinned.auto.tfvars.json"
$pinned = [ordered]@{
    tenant_id                           = $TenantId
    shared_services_subscription_id     = $SubscriptionId
    location                            = $Location
    shared_services_resource_group      = $SharedRg
    key_vault_name                      = $KeyVaultName
    key_vault_resource_group            = $KeyVaultRg
    container_registry_name             = $AcrName
    container_registry_resource_group   = $(if ($AcrName) { $AcrRg } else { "" })
    agent_vm_name                       = $AgentVmName
    agent_vnet_id                       = $AgentVnetId
    agent_subnet_name                   = $AgentSubnetName
    resource_tag_name                   = $CostTagName
    resource_tag_value                  = $CostTagValue
    state_storage_account               = $StateAccount
    cert_identity_client_id             = $id.Data.clientId
    lets_encrypt_job_name               = $JobName
    container_apps_environment          = $JobEnvironment
    log_analytics_workspace_customer_id = $WorkspaceCustomerId
    github_identity_client_id           = $gi.Data.clientId
}
# Opt-in keys: written only for the features switched on.
if ($zoneGrantsEnabled) {
    # For the workflow's grant step: whom to give the DNS-01 role, and which.
    $pinned.cert_identity_principal_id = $CertPrincipalId
    $pinned.cert_dns_role              = $CertDnsRole
}
if ($createClusterEnabled) {
    # bootstrap-cluster-identities.yml (step 12b).
    $pinned.identities_identity_client_id = $ii.Data.clientId
    $pinned.identities_resource_group     = $SharedRg
    $pinned.identities_state_container    = $IdentitiesContainer
    $pinned.node_pool_role                = $NodePoolRole
    $pinned.app_identity_role             = $AppIdentityRole
}
if ($runnersEnabled) {
    # The runners job (step 12c) and what scripts/runners-job.sh applies with.
    $pinned.runners_job_name           = $RunnersJobName
    $pinned.runners_resource_group     = $RunnersRg
    $pinned.runners_identity_name      = $RunnersIdentity
    $pinned.runners_identity_client_id = $identities[$RunnersIdentity].clientId
    $pinned.runners_environment_id     = $RunnersEnvironmentId
}
if ($environmentsEnabled) {
    # environment-network.yml and environment-dns.yml (step 12d).
    $pinned.environment_network_identity_client_id = $envUnits.network.Identity.clientId
    $pinned.environment_network_state_container    = $envUnits.network.Container
    $pinned.environment_network_role               = $envUnits.network.Role
    $pinned.environment_dns_identity_client_id     = $envUnits.dns.Identity.clientId
    $pinned.environment_dns_state_container        = $envUnits.dns.Container
    $pinned.environment_dns_role                   = $envUnits.dns.Role
}
$pinnedJson = $pinned | ConvertTo-Json
$headers = @{ Authorization = "Bearer $installToken"; Accept = "application/vnd.github+json" }
$fileUri = "https://api.github.com/repos/$GithubOrg/$GithubRepoName/contents/pinned.auto.tfvars.json"
$sha = $null
try { $sha = (Invoke-RestMethod -Method Get -Uri $fileUri -Headers $headers).sha }
catch { if ($_.Exception.Response.StatusCode.value__ -ne 404) { Write-Error "Could not read pinned.auto.tfvars.json from $GithubOrg/$GithubRepoName -- $_"; exit 1 } }
$body = [ordered]@{
    message = "Update pinned.auto.tfvars.json via setup-pipeline.ps1"
    content = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pinnedJson))
}
if ($sha) { $body.sha = $sha }
try {
    Invoke-RestMethod -Method Put -Uri $fileUri -Headers $headers -Body ($body | ConvertTo-Json) -ContentType "application/json" | Out-Null
    Write-Host "  $(if ($sha) { 'updated' } else { 'created' }) in $GithubOrg/$GithubRepoName (git pull to see it locally)"
} catch {
    Write-Error "Could not write pinned.auto.tfvars.json to $GithubOrg/$GithubRepoName -- $_"
    exit 1
}
Remove-Variable installToken -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "================================================================"
Write-Host "Phase 1 done. Certificates are issued by the job, not by this script."
Write-Host "  Job:        $JobName in $SharedRg -- weekly, '$JobCron' UTC"
Write-Host "  Runs as:    $CertIdentity ($($id.Data.clientId))"
Write-Host "  Workflow:   $GithubIdentity, trusted for $GithubSubject"
Write-Host "  Logs:       $LogWorkspace"
Write-Host "  State:      $StateAccount/$StateContainer/$StateKey"
Write-Host "  Key Vault:  $KeyVaultName"
if ($blocked.Count -gt 0) {
    Write-Host ""
    Write-Host "The vault guard will skip (the job checks again on every run):"
    foreach ($b in $blocked) { Write-Host "  - $b" }
}
Write-Host ""
Write-Host "Issue the certificates now -- in ${GithubOrg}/${GithubRepoName}:"
Write-Host "  Actions -> 'Run lets encrypt certificate job' -> Run workflow"
Write-Host "  (.github/workflows/lets-encrypt.yml; Sync from Settings brings it into the repo)"
Write-Host "or start the job directly:"
Write-Host "  az containerapp job start --name $JobName --resource-group $SharedRg"
Write-Host ""
Write-Host "Check a certificate afterwards:"
Write-Host "  az keyvault secret show --vault-name $KeyVaultName -n <prefix>-dns-zone-certs --query `"{expires:attributes.expires, tags:tags}`""
Write-Host "================================================================"
if ($runnersEnabled) {
    Write-Host "  Runners:    $RunnersJobName (Actions -> 'Install GitOps Manager runners'), as $RunnersIdentity"
}
if ($environmentsEnabled) {
    Write-Host "  Environments: environment-network.yml as $($envUnits.network.IdentityName), environment-dns.yml as $($envUnits.dns.IdentityName) (their roles in $($AksSubs -join ', '))"
}
