param(
  [Parameter(Mandatory = $true)]
  [string]$VaultPath,

  [Parameter(Mandatory = $true)]
  [string]$RepoUrl
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
  param([string]$Message)
  Write-Host "[STEP] $Message" -ForegroundColor Cyan
}

function Assert-Command {
  param([string]$Name)
  if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
    throw "Required command not found: $Name"
  }
}

function Copy-Template {
  param(
    [string]$From,
    [string]$To
  )

  $exclude = @(
    ".git",
    "node_modules",
    "public",
    ".quartz-cache",
    "prof"
  )

  $items = Get-ChildItem -Path $From -Force
  foreach ($item in $items) {
    if ($exclude -contains $item.Name) {
      continue
    }

    $dest = Join-Path $To $item.Name
    if ($item.PSIsContainer) {
      Copy-Item -Path $item.FullName -Destination $dest -Recurse -Force
    } else {
      Copy-Item -Path $item.FullName -Destination $dest -Force
    }
  }
}

function Replace-InFile {
  param(
    [string]$Path,
    [string]$Pattern,
    [string]$Replacement
  )

  $content = Get-Content -Path $Path -Raw
  $newContent = [regex]::Replace($content, $Pattern, $Replacement)
  if ($newContent -ne $content) {
    Set-Content -Path $Path -Value $newContent -NoNewline
  }
}

function Set-WorkflowBranch {
  param(
    [string]$Path,
    [string]$Branch
  )

  $content = Get-Content -Path $Path -Raw

  $content = [regex]::Replace(
    $content,
    '(?ms)(on:\s*\r?\n\s*push:\s*\r?\n\s*branches:\s*\r?\n\s*-\s*)([^\r\n]+)',
    '$1' + $Branch
  )

  $content = [regex]::Replace(
    $content,
    '(?ms)(on:[\s\S]*?pull_request:\s*\r?\n\s*branches:\s*\r?\n\s*-\s*)([^\r\n]+)',
    '$1' + $Branch
  )

  $content = [regex]::Replace(
    $content,
    'refs/heads/[^''"\s]+',
    "refs/heads/$Branch"
  )

  Set-Content -Path $Path -Value $content -NoNewline
}

function Get-RepoInfo {
  param([string]$Url)

  $normalized = $Url.Trim().TrimEnd("/")
  if ($normalized -match '^https://github\.com/([^/]+)/([^/]+?)(?:\.git)?$') {
    return [pscustomobject]@{
      User = $Matches[1]
      Name = $Matches[2]
      Url  = "https://github.com/$($Matches[1])/$($Matches[2]).git"
    }
  }

  throw "RepoUrl must be a GitHub HTTPS URL like https://github.com/user/repo or https://github.com/user/repo.git"
}

function Ensure-GitHubRepoExists {
  param(
    [string]$Owner,
    [string]$Name,
    [string]$Homepage
  )

  Assert-Command gh

  $fullName = "$Owner/$Name"
  
  # Check if repo already exists (suppress errors)
  $repoCheck = $null
  try {
    $repoCheck = & gh repo view $fullName --json name --jq .name 2>&1 | Out-Null
  } catch {
    # Repo doesn't exist, that's expected
  }
  $repoExists = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($repoCheck))
  
  if ($repoExists) {
    Write-Step "GitHub repository already exists: $fullName"
    return
  }

  Write-Step "Creating GitHub repository: $fullName"
  & gh repo create $fullName --public --description "$SiteTitle - Quartz digital garden" --homepage $Homepage 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "Failed to create GitHub repository with gh CLI: $fullName"
  }
}

Assert-Command git
Assert-Command node
Assert-Command npm

$repoInfo = Get-RepoInfo -Url $RepoUrl
$GitHubUser = $repoInfo.User
$RepoName = $repoInfo.Name
$repoUrl = $repoInfo.Url

$sourceRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$resolvedVault = (Resolve-Path $VaultPath).Path

if (-not (Test-Path $resolvedVault -PathType Container)) {
  throw "Vault path does not exist or is not a folder: $VaultPath"
}

$mdFiles = @(Get-ChildItem -Path $resolvedVault -Recurse -File -Include *.md)
if ($mdFiles.Count -eq 0) {
  throw "No markdown files found in vault path: $resolvedVault"
}

$SiteTitle = ($RepoName -replace "-", " ")
$Branch = git -C $sourceRoot branch --show-current
if ([string]::IsNullOrWhiteSpace($Branch)) {
  $Branch = "my-quartz-v4"
}

$newSitePath = Join-Path (Split-Path -Parent $sourceRoot) $RepoName
$baseUrl = "$GitHubUser.github.io/$RepoName"
$homepage = "https://$baseUrl"

if (Test-Path $newSitePath) {
  throw "Output folder already exists: $newSitePath"
}

Write-Step "Creating site folder: $newSitePath"
New-Item -Path $newSitePath -ItemType Directory | Out-Null

Write-Step "Copying Quartz template into new site"
Copy-Template -From $sourceRoot -To $newSitePath

Write-Step "Replacing content with your new vault"
$contentPath = Join-Path $newSitePath "content"
Get-ChildItem -Path $contentPath -Force | Remove-Item -Force -Recurse
Copy-Item -Path (Join-Path $resolvedVault "*") -Destination $contentPath -Recurse -Force

Write-Step "Updating quartz.config.ts"
$configPath = Join-Path $newSitePath "quartz.config.ts"
Replace-InFile -Path $configPath -Pattern 'pageTitle:\s*"[^"]*"' -Replacement "pageTitle: `"$SiteTitle`""
Replace-InFile -Path $configPath -Pattern 'baseUrl:\s*"[^"]*"' -Replacement "baseUrl: `"$baseUrl`""

Write-Step "Updating package.json metadata"
$packagePath = Join-Path $newSitePath "package.json"
$pkg = Get-Content -Path $packagePath -Raw | ConvertFrom-Json
$pkg.name = ($RepoName.ToLowerInvariant() -replace "[^a-z0-9-]", "-")
$pkg.description = "$SiteTitle - Quartz digital garden"
$pkg.homepage = $homepage
if (-not $pkg.repository) {
  $pkg | Add-Member -MemberType NoteProperty -Name repository -Value @{ type = "git"; url = $repoUrl }
} else {
  $pkg.repository.type = "git"
  $pkg.repository.url = $repoUrl
}
$pkg | ConvertTo-Json -Depth 100 | Set-Content -Path $packagePath

Write-Step "Updating workflow branch targets"
$deployWorkflow = Join-Path $newSitePath ".github/workflows/deploy-to-github-pages.yaml"
$ciWorkflow = Join-Path $newSitePath ".github/workflows/ci.yaml"
if (Test-Path $deployWorkflow) { Set-WorkflowBranch -Path $deployWorkflow -Branch $Branch }
if (Test-Path $ciWorkflow) { Set-WorkflowBranch -Path $ciWorkflow -Branch $Branch }

Write-Step "Installing dependencies"
Push-Location $newSitePath
npm install

Write-Step "Running checks"
npm run check

Write-Step "Building Quartz"
npx quartz build

Write-Step "Initializing git and committing"
git init
git checkout -b $Branch
git add -A
git commit -m "init: create $RepoName Quartz site from vault"

Ensure-GitHubRepoExists -Owner $GitHubUser -Name $RepoName -Homepage $homepage

git remote add origin $repoUrl

Write-Step "Pushing to remote"
git push -u origin $Branch

Pop-Location

Write-Host "" 
Write-Host "Done." -ForegroundColor Green
Write-Host "New site folder: $newSitePath"
Write-Host "GitHub Pages URL: https://$baseUrl/"
