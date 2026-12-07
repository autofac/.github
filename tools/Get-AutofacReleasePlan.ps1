<#
.SYNOPSIS
    Lists the Autofac repositories that must be updated after a package release, in the order to release them.
.DESCRIPTION
    Reads every repository cloned in the workspace at its remote default branch, works out which packages each one produces from its src/ projects, and finds every repository that references a released package, directly or through another repository in the cascade. Each one gets a level: a repository can be released once everything at lower levels has reached NuGet.

    Package references in test projects count, because a test project that references an unreleased version fails to restore. A repository without default.proj, such as Examples, produces no packages and lands last.

    A plan is only as complete as the workspace. Before planning, the script compares the clones with the organization's repositories that are not archived, and warns about every one that is missing, because a missing clone silently drops that repository and everything that depends on it. It also warns when a repository could not be fetched, when -NoFetch reads refs more than a day old, and when a clone's local default branch is behind the remote.

    The script only reads. It fetches each repository, but changes no files, branches, or remote state.
.PARAMETER Package
    The package IDs that were just released, such as Autofac. A package produced by one of the workspace repositories pulls that repository in at level 0.
.PARAMETER WorkspacePath
    The folder holding a clone of each Autofac repository. Defaults to the parent of the clone this script is in.
.PARAMETER NoFetch
    Uses the remote-tracking branches as they are, without fetching.
.PARAMETER ExpectedRepository
    The repository names the workspace should hold. Defaults to every repository in the autofac organization that is not archived, listed with gh. When gh cannot list them, the script warns and skips the check.
.OUTPUTS
    One object per repository with Level, Repository, DefaultBranch, LastTag, Packages, and References properties. References lists each reference to a package in the cascade as "Name Version", marked "(test)" when only a test project uses it. LastTag is empty for a repository that has never been released.
.EXAMPLE
    ./tools/Get-AutofacReleasePlan.ps1 -Package Autofac | Format-Table -AutoSize

    Shows every repository to update after a core Autofac release, grouped by level.
.EXAMPLE
    ./tools/Get-AutofacReleasePlan.ps1 -Package Autofac.Owin -WorkspacePath ~/dev/autofac

    Shows what to update after releasing Autofac.Owin: Autofac.Mvc.Owin, Autofac.WebApi.Owin, and Examples.
#>
[CmdletBinding()]
[OutputType([PSCustomObject])]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string[]]$Package,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$WorkspacePath = (Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent),

    [Parameter()]
    [switch]$NoFetch,

    [Parameter()]
    [string[]]$ExpectedRepository
)

Set-StrictMode -Version Latest

$WorkspacePath = $PSCmdlet.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WorkspacePath)

# Runs git in one repository and returns its output lines, throwing when it fails.
function Invoke-Git {
    param([string]$RepositoryPath, [string[]]$ArgumentList)

    $output = & git -C $RepositoryPath @ArgumentList 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git $($ArgumentList -join ' ') in $RepositoryPath failed: $output"
    }

    return $output
}

# Reads one repository at its default branch: the packages its src/ projects produce and the packages it references.
function Read-Repository {
    param([System.IO.DirectoryInfo]$Directory, [bool]$Fetch)

    $origin = & git -C $Directory.FullName remote get-url origin 2>$null
    if ($LASTEXITCODE -ne 0 -or $origin -notmatch 'github\.com[:/]autofac/(?<name>[^/]+?)(\.git)?$') {
        return $null
    }

    $name = $Matches['name']
    if ($Fetch) {
        & git -C $Directory.FullName fetch --quiet --tags origin 2>$null
        if ($LASTEXITCODE -ne 0) {
            # Documentation moves its version tag on purpose, and fetching tags refuses to clobber the local copy.
            & git -C $Directory.FullName fetch --quiet origin 2>$null
        }

        if ($LASTEXITCODE -ne 0) {
            Write-Warning -Message "Could not fetch $name. The plan uses whatever was fetched last."
        }
    }
    else {
        $fetchHead = Join-Path -Path $Directory.FullName -ChildPath '.git/FETCH_HEAD'
        if (-not (Test-Path -LiteralPath $fetchHead -PathType Leaf)) {
            Write-Warning -Message "$name has never been fetched, so its remote refs may be stale. Run without -NoFetch."
        }
        elseif ((Get-Item -LiteralPath $fetchHead).LastWriteTimeUtc -lt [datetime]::UtcNow.AddDays(-1)) {
            Write-Warning -Message "$name was last fetched more than a day ago. Run without -NoFetch."
        }
    }

    $branch = 'develop'
    & git -C $Directory.FullName rev-parse --quiet --verify 'refs/remotes/origin/develop' 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        $branch = 'main'
    }

    $ref = "refs/remotes/origin/$branch"
    & git -C $Directory.FullName rev-parse --quiet --verify "refs/heads/$branch" 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $behind = [int](Invoke-Git -RepositoryPath $Directory.FullName -ArgumentList @('rev-list', '--count', "refs/heads/$branch..$ref"))
        if ($behind -gt 0) {
            Write-Warning -Message "In $name, local $branch is $behind commits behind origin/$branch. The plan reads origin/$branch, but update the clone before working in it."
        }
    }

    $files = Invoke-Git -RepositoryPath $Directory.FullName -ArgumentList @('ls-tree', '-r', '--name-only', $ref)
    $isLibrary = $files -contains 'default.proj'
    $packages = [System.Collections.Generic.List[string]]::new()
    $references = [System.Collections.Generic.List[PSCustomObject]]::new()

    foreach ($file in $files | Where-Object -FilterScript { $_ -match '^(src|test)/.+\.(csproj|props)$' }) {
        $content = (Invoke-Git -RepositoryPath $Directory.FullName -ArgumentList @('show', "${ref}:$file")) -join "`n"
        $shipped = $file.StartsWith('src/')

        if ($isLibrary -and $shipped -and $file.EndsWith('.csproj') -and $content -notmatch '<IsPackable>\s*false\s*</IsPackable>') {
            $id = [System.IO.Path]::GetFileNameWithoutExtension($file)
            if ($content -match '<PackageId>\s*([^<\s]+)\s*</PackageId>') {
                $id = $Matches[1]
            }
            elseif ($content -match '<AssemblyName>\s*([^<\s$]+)\s*</AssemblyName>') {
                $id = $Matches[1]
            }

            $packages.Add($id)
        }

        foreach ($match in [regex]::Matches($content, '<PackageReference\s+Include="(?<name>[^"]+)"\s+Version="(?<version>[^"$]+)"')) {
            $references.Add([PSCustomObject]@{
                    Name    = $match.Groups['name'].Value
                    Version = $match.Groups['version'].Value
                    Shipped = $shipped
                })
        }
    }

    $lastTag = & git -C $Directory.FullName describe --tags --abbrev=0 'refs/remotes/origin/main' 2>$null
    if ($LASTEXITCODE -ne 0) {
        $lastTag = ''
    }

    return [PSCustomObject]@{
        Name          = $name
        Repository    = $Directory.Name
        DefaultBranch = $branch
        LastTag       = $lastTag
        Packages      = @($packages | Sort-Object -Unique)
        References    = @($references)
    }
}

# A foreach statement rather than ForEach-Object, so callers' -WarningVariable sees the per-repository warnings.
$repositories = [System.Collections.Generic.List[PSCustomObject]]::new()
foreach ($directory in Get-ChildItem -LiteralPath $WorkspacePath -Directory -Force) {
    if (-not (Test-Path -LiteralPath (Join-Path -Path $directory.FullName -ChildPath '.git'))) {
        continue
    }

    Write-Verbose -Message "Reading $($directory.Name)."
    $read = Read-Repository -Directory $directory -Fetch (-not $NoFetch.IsPresent)
    if ($read) {
        $repositories.Add($read)
    }
}

if (-not $PSBoundParameters.ContainsKey('ExpectedRepository')) {
    $listed = & gh repo list autofac --no-archived --limit 1000 --json name --jq '.[].name' 2>$null
    if ($LASTEXITCODE -eq 0) {
        $ExpectedRepository = @($listed)
    }
    else {
        Write-Warning -Message 'Could not list the autofac repositories with gh, so the plan cannot tell whether the workspace is missing any.'
    }
}

$cloned = @($repositories | ForEach-Object -Process { $_.Name })
foreach ($missing in @($ExpectedRepository | Where-Object -FilterScript { $_ -and $_ -notin $cloned })) {
    Write-Warning -Message "autofac/$missing is not cloned in $WorkspacePath, so the plan leaves out it and everything that depends on it. Clone it beside the others and run the plan again."
}

$producer = @{}
foreach ($repository in $repositories) {
    foreach ($id in $repository.Packages) {
        $producer[$id] = $repository.Repository
    }
}

$unknown = @($Package | Where-Object -FilterScript { -not $producer.ContainsKey($_) })
if ($unknown.Count -gt 0) {
    throw "No repository in $WorkspacePath produces $($unknown -join ', ')."
}

# Levels are the longest path from a released package. A repository's level is one more than the
# highest level among the cascade repositories it references, so everything it needs ships first.
$level = @{}
foreach ($id in $Package) {
    $level[$producer[$id]] = 0
}

$released = [System.Collections.Generic.HashSet[string]]::new([string[]]$Package)
for ($pass = 0; $pass -le $repositories.Count; $pass++) {
    $changed = $false
    foreach ($repository in $repositories) {
        $dependencies = @($repository.References |
                Where-Object -FilterScript { $producer.ContainsKey($_.Name) -and $producer[$_.Name] -ne $repository.Repository } |
                ForEach-Object -Process { $producer[$_.Name] } |
                Where-Object -FilterScript { $level.ContainsKey($_) } |
                Sort-Object -Unique)
        $usesRelease = @($repository.References | Where-Object -FilterScript { $released.Contains($_.Name) }).Count -gt 0
        if ($dependencies.Count -eq 0 -and -not $usesRelease) {
            continue
        }

        $candidate = 1 + [int](@($dependencies | ForEach-Object -Process { $level[$_] }) + @(0) | Measure-Object -Maximum).Maximum
        if ($level.ContainsKey($repository.Repository) -and $level[$repository.Repository] -eq 0) {
            continue
        }

        if (-not $level.ContainsKey($repository.Repository) -or $level[$repository.Repository] -lt $candidate) {
            $level[$repository.Repository] = $candidate
            $changed = $true
        }
    }

    if (-not $changed) {
        break
    }

    if ($pass -eq $repositories.Count) {
        throw 'The repositories reference each other in a cycle, so no release order exists.'
    }
}

# Repositories that produce no packages, such as Examples, depend on everything they reference and go last.
$cascade = @($repositories | Where-Object -FilterScript { $level.ContainsKey($_.Repository) })
$producers = @($cascade | Where-Object -FilterScript { $_.Packages.Count -gt 0 })
$last = 1 + [int](@($producers | ForEach-Object -Process { $level[$_.Repository] }) | Measure-Object -Maximum).Maximum
$cascadePackages = @($producers | ForEach-Object -Process { $_.Packages })
foreach ($repository in $cascade | Where-Object -FilterScript { $_.Packages.Count -eq 0 }) {
    $level[$repository.Repository] = $last
}

$repositories |
    Where-Object -FilterScript { $level.ContainsKey($_.Repository) } |
    ForEach-Object -Process {
        $inCascade = @($_.References | Where-Object -FilterScript { $_.Name -in $cascadePackages })
        $shippedNames = @($inCascade | Where-Object -Property Shipped | ForEach-Object -Process { $_.Name })
        [PSCustomObject]@{
            Level         = $level[$_.Repository]
            Repository    = $_.Repository
            DefaultBranch = $_.DefaultBranch
            LastTag       = $_.LastTag
            Packages      = $_.Packages
            References    = @($inCascade |
                    Group-Object -Property Name, Version |
                    ForEach-Object -Process {
                        $first = $_.Group[0]
                        "$($first.Name) $($first.Version)$(if ($first.Name -notin $shippedNames) { ' (test)' })"
                    } |
                    Sort-Object)
        }
    } |
    Sort-Object -Property Level, Repository
