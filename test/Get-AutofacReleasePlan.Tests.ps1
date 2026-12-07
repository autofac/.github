Set-StrictMode -Version Latest

BeforeAll {
    $script:plan = Join-Path -Path $PSScriptRoot -ChildPath '../tools/Get-AutofacReleasePlan.ps1'

    # Creates a repository whose origin is itself, so origin/<branch> exists without a network.
    function Initialize-TestRepository {
        param(
            [string]$Name,
            [hashtable]$File,
            [string]$Branch = 'develop',
            [string]$Tag
        )

        $path = Join-Path -Path $TestDrive -ChildPath $Name
        New-Item -ItemType Directory -Path $path | Out-Null
        & git -C $path init --quiet --initial-branch $Branch
        & git -C $path config user.email 'test@example.com'
        & git -C $path config user.name 'Test'
        foreach ($relative in $File.Keys) {
            $target = Join-Path -Path $path -ChildPath $relative
            New-Item -ItemType Directory -Path (Split-Path -Path $target -Parent) -Force | Out-Null
            Set-Content -LiteralPath $target -Value $File[$relative]
        }

        & git -C $path add --all
        & git -C $path commit --quiet --message 'Initial commit'
        if ($Branch -eq 'develop') {
            & git -C $path branch main
        }

        if ($Tag) {
            & git -C $path tag $Tag
        }

        & git -C $path remote add origin "https://github.com/autofac/$Name.git"
        & git -C $path update-ref "refs/remotes/origin/$Branch" HEAD
        if ($Branch -eq 'develop') {
            & git -C $path update-ref 'refs/remotes/origin/main' HEAD
        }
    }

    # Returns project XML with the given package ID and package references.
    function Get-ProjectXml {
        param([string]$PackageId, [hashtable]$Reference = @{})

        $items = $Reference.Keys | ForEach-Object -Process { "<PackageReference Include=`"$_`" Version=`"$($Reference[$_])`" />" }
        $id = if ($PackageId) { "<PackageId>$PackageId</PackageId>" } else { '' }
        return "<Project><PropertyGroup>$id</PropertyGroup><ItemGroup>$($items -join '')</ItemGroup></Project>"
    }

    Initialize-TestRepository -Name 'Core' -Tag 'v1.0.0' -File @{
        'default.proj'          = '<Project />'
        'src/Core/Core.csproj'  = Get-ProjectXml -PackageId 'Autofac'
    }
    Initialize-TestRepository -Name 'Owin' -Tag 'v1.0.0' -File @{
        'default.proj'                  = '<Project />'
        'src/Owin/Owin.csproj'          = Get-ProjectXml -PackageId 'Autofac.Owin' -Reference @{ 'Autofac' = '1.0.0' }
    }
    Initialize-TestRepository -Name 'Mvc' -Tag 'v1.0.0' -File @{
        'default.proj'                  = '<Project />'
        'src/Mvc/Mvc.csproj'            = Get-ProjectXml -PackageId 'Autofac.Mvc5' -Reference @{ 'Autofac' = '1.0.0' }
    }
    Initialize-TestRepository -Name 'MvcOwin' -Tag 'v1.0.0' -File @{
        'default.proj'                  = '<Project />'
        'src/MvcOwin/MvcOwin.csproj'    = Get-ProjectXml -PackageId 'Autofac.Mvc5.Owin' -Reference @{ 'Autofac.Owin' = '1.0.0'; 'Autofac.Mvc5' = '1.0.0' }
    }
    Initialize-TestRepository -Name 'Tested' -File @{
        'default.proj'                  = '<Project />'
        'src/Tested/Tested.csproj'      = Get-ProjectXml -PackageId 'Autofac.Tested' -Reference @{ 'Autofac' = '1.0.0' }
        'test/Tested.Test/Tested.Test.csproj' = Get-ProjectXml -Reference @{ 'Autofac.Owin' = '1.0.0' }
    }
    Initialize-TestRepository -Name 'Unrelated' -Tag 'v1.0.0' -File @{
        'default.proj'                  = '<Project />'
        'src/Other/Other.csproj'        = Get-ProjectXml -PackageId 'Other' -Reference @{ 'Newtonsoft.Json' = '13.0.3' }
    }
    Initialize-TestRepository -Name 'Samples' -Branch 'main' -File @{
        'src/Sample/Sample.csproj'      = Get-ProjectXml -Reference @{ 'Autofac.Mvc5.Owin' = '1.0.0' }
    }
}

Describe 'Get-AutofacReleasePlan' {
    Context 'After a core release' {
        BeforeAll {
            $script:result = @(& $script:plan -Package 'Autofac' -WorkspacePath $TestDrive -NoFetch)
            $script:levels = @{}
            $script:result | ForEach-Object -Process { $script:levels[$_.Repository] = $_.Level }
        }

        It 'Puts the released repository at level 0' {
            $script:levels['Core'] | Should -Be 0
        }

        It 'Puts direct dependents at level 1' {
            $script:levels['Owin'] | Should -Be 1
            $script:levels['Mvc'] | Should -Be 1
        }

        It 'Puts a repository after everything it references' {
            $script:levels['MvcOwin'] | Should -Be 2
        }

        It 'Counts references from test projects' {
            $script:levels['Tested'] | Should -Be 2
        }

        It 'Puts a repository without packages last' {
            $script:levels['Samples'] | Should -Be 3
        }

        It 'Leaves out repositories the release does not reach' {
            $script:levels.ContainsKey('Unrelated') | Should -BeFalse
        }

        It 'Reports an unreleased repository with no last tag' {
            ($script:result | Where-Object -Property Repository -EQ -Value 'Tested').LastTag | Should -BeNullOrEmpty
        }

        It 'Marks references used only by tests' {
            ($script:result | Where-Object -Property Repository -EQ -Value 'Tested').References | Should -Contain 'Autofac.Owin 1.0.0 (test)'
        }

        It 'Reads the package ID from the project' {
            ($script:result | Where-Object -Property Repository -EQ -Value 'Mvc').Packages | Should -Be @('Autofac.Mvc5')
        }
    }

    Context 'After an integration release' {
        It 'Includes only what depends on the released package' {
            $result = @(& $script:plan -Package 'Autofac.Owin' -WorkspacePath $TestDrive -NoFetch)
            $result.Repository | Should -Be @('Owin', 'MvcOwin', 'Tested', 'Samples')
        }
    }

    Context 'With an unknown package' {
        It 'Throws' {
            { & $script:plan -Package 'Autofac.Missing' -WorkspacePath $TestDrive -NoFetch } | Should -Throw '*Autofac.Missing*'
        }
    }
}
