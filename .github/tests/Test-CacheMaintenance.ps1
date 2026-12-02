param(
    [Parameter(Mandatory = $true)]
    [string] $ALGoSource,
    [Parameter(Mandatory = $true)]
    [string] $BchSource
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-Equal($Actual, $Expected, [string] $Because) {
    if ($Actual -cne $Expected) {
        throw "$Because : expected '$Expected', got '$Actual'"
    }
}

$pipelinePath = Join-Path $ALGoSource 'Actions\RunPipeline\RunPipeline.ps1'
$bchPath = Join-Path $BchSource 'ContainerHandling\Flush-ContainerHelperCache.ps1'
$parseErrors = $null
$pipelineAst = [System.Management.Automation.Language.Parser]::ParseFile($pipelinePath, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw $parseErrors }
$calls = @($pipelineAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and
    $node.GetCommandName() -eq 'Flush-ContainerHelperCache'
}, $true))
Assert-Equal $calls.Count 1 'Exactly one production maintenance call must be reviewed'
$productionCall = $calls[0].Extent.Text
# Only this literal-selector command is extracted; no production pipeline setup runs.
if ($productionCall -notmatch "^Flush-ContainerHelperCache -cache '[a-zA-Z,]+' -keepdays \`$settings.cacheKeepDays$") {
    throw "Production maintenance call changed shape: $productionCall"
}
$bchAst = [System.Management.Automation.Language.Parser]::ParseFile($bchPath, [ref]$null, [ref]$parseErrors)
if ($parseErrors) { throw $parseErrors }
$definitions = @($bchAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $node.Name -eq 'Flush-ContainerHelperCache'
}, $true))
Assert-Equal $definitions.Count 1 'Full BCH function must be present'
$functionText = $definitions[0].Extent.Text
# The two direct .NET deletions consume guarded enumeration results, not arbitrary paths.
$deletions = @($definitions[0].FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
    $node.Member.Extent.Text -eq 'Delete'
}, $true))
Assert-Equal $deletions.Count 2 'Review new direct deletion sites before changing the pin'
foreach ($deletion in $deletions) {
    Assert-Equal $deletion.Extent.Text '[System.IO.Directory]::Delete($_.FullName, $true)' 'Unexpected direct deletion'
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) ('algo-cache-contract-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $root
$root = (Resolve-Path -LiteralPath $root).Path
$results = @()
try {
    foreach ($regression in @($false, $true)) {
        foreach ($days in @(3, 0)) {
            foreach ($variant in @('legacy', 'explicit')) {
                if ($regression -and ($days -ne 3 -or $variant -ne 'explicit')) { continue }
                $scenario = "$variant keepDays=$days"
                if ($regression) { $scenario += ' mixed-case negative control' }
                Write-Host "RUN: $scenario"
                $caseRoot = Join-Path $root "$regression-$days-$variant"
                $helper = Join-Path $caseRoot 'helper'
                $artifacts = Join-Path $caseRoot 'artifacts'
                $nuget = Join-Path $caseRoot 'nuget'
                $wholesale = @(
                    'extensions\original-demo-us',
                    'extensions\original-demo-us-newsyntax',
                    'demo-us-files',
                    'extensions\original-demo-us-al',
                    'extensions\applications-demo-us',
                    'extensions\sandbox-applications-demo-us',
                    'extensions\onprem-applications-demo-us',
                    'sandbox-demo-bakfolders',
                    'onprem-demo-bakfolders'
                )
                foreach ($folder in $wholesale + @('compiler\old', 'compiler\recent')) {
                    $path = Join-Path $helper $folder
                    $null = New-Item -ItemType Directory -Path $path -Force
                    Set-Content -LiteralPath (Join-Path $path 'payload') -Value 'fixture'
                }
                (Get-Item (Join-Path $helper 'compiler\old')).CreationTimeUtc = [datetime]::UtcNow.AddDays(-10)
                foreach ($age in @('old', 'recent')) {
                    $path = Join-Path $artifacts "sandbox\30\$age"
                    $null = New-Item -ItemType Directory -Path $path -Force
                    Set-Content -LiteralPath (Join-Path $path 'LastUsed') -Value 'fixture'
                    $package = Join-Path $nuget "package\$age"
                    $null = New-Item -ItemType Directory -Path $package -Force
                    Set-Content -LiteralPath (Join-Path $package 'payload') -Value 'fixture'
                    if ($age -eq 'old') {
                        (Get-Item (Join-Path $path 'LastUsed')).LastWriteTime = [datetime]::Now.AddDays(-10)
                        (Get-Item $package).LastWriteTime = [datetime]::Now.AddDays(-10)
                    }
                }
                Set-Content -LiteralPath (Join-Path $helper 'unselected.txt') -Value 'fixture'
                $source = $functionText
                if ($regression) {
                    # In-memory negative control restores the original case-sensitive selector defect.
                    $source = $source.Replace("Contains('calsourcecache')", "Contains('calSourceCache')").
                        Replace("Contains('filescache')", "Contains('filesCache')").
                        Replace("Contains('alsourcecache')", "Contains('alSourceCache')").
                        Replace("Contains('applicationcache')", "Contains('applicationCache')").
                        Replace("Contains('bakfoldercache')", "Contains('bakFolderCache')")
                    if ($source -ceq $functionText) { throw 'Regression control did not change source' }
                }
                $module = New-Module -ArgumentList $caseRoot, $helper, $artifacts, $nuget, $source -ScriptBlock {
                    param($FixtureRoot, $Helper, $Artifacts, $Nuget, $Source)
                    $script:bcContainerHelperConfig = @{
                        hostHelperFolder = $Helper
                        bcartifactsCacheFolder = $Artifacts
                        BcNuGetCacheFolder = $Nuget
                    }
                    $script:dockerCalls = [System.Collections.Generic.List[string]]::new()
                    $script:unexpected = [System.Collections.Generic.List[string]]::new()
                    function Assert-FixturePath([string] $Path) {
                        # Windows PowerShell's .NET rejects wildcards before Get-Item expands them.
                        $full = [System.IO.Path]::GetFullPath($Path.Replace('*', 'fixture').Replace('?', 'x'))
                        if (-not $full.StartsWith($FixtureRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                            throw "Filesystem access outside fixture: $Path"
                        }
                    }
                    function Get-ChildItem {
                        param([string] $Path)
                        Assert-FixturePath $Path
                        Microsoft.PowerShell.Management\Get-ChildItem -Path $Path | ForEach-Object {
                            Assert-FixturePath $_.FullName
                            if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Fixture contains a reparse point' }
                            $_
                        }
                    }
                    function Get-Item {
                        [CmdletBinding()]
                        param([Parameter(Position = 0)][string] $Path)
                        Assert-FixturePath $Path
                        Microsoft.PowerShell.Management\Get-Item -Path $Path | ForEach-Object {
                            Assert-FixturePath $_.FullName
                            if ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw 'Fixture contains a reparse point' }
                            $_
                        }
                    }
                    function Remove-Item {
                        [CmdletBinding()]
                        param([Parameter(Position = 0)][string] $Path, [switch] $Recurse, [switch] $Force)
                        Assert-FixturePath $Path
                        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $Path -Recurse:$Recurse -Force:$Force
                    }
                    function InitTelemetryScope { param($name, $parameterValues, $includeParameters) @{} }
                    function TrackException { param($telemetryScope, $errorRecord) }
                    function TrackTrace { param($telemetryScope) }
                    function Get-BestGenericImageName { 'generic:current' }
                    function DockerDo {
                        [CmdletBinding()]
                        param($command, $parameters, $imageName)
                        $call = "$command $($parameters -join ' ') $imageName"
                        $script:dockerCalls.Add($call)
                        if ($command -ne 'rmi' -or ($parameters -join ' ') -ne '--force' -or
                            $imageName -notin @('old-id', 'recent-id', 'obsolete-id')) {
                            $script:unexpected.Add($call)
                            throw "Unexpected DockerDo call: $call"
                        }
                        $true
                    }
                    function docker {
                        $call = $args -join ' '
                        $script:dockerCalls.Add($call)
                        switch -Exact ($call) {
                            'container ls --format {{.ID}}:{{.Names}} --no-trunc -a --filter status=exited' { 'stopped-id:sentinel'; return }
                            'inspect stopped-id' {
                                '{"state":{"FinishedAt":"2020-01-01T00:00:00Z"},"Config":{"Labels":{"maintainer":"Dynamics SMB"}}}'
                                return
                            }
                            'rm stopped-id -f' { return }
                            'images --no-trunc --format {{.Repository}}:{{.Tag}}|{{.ID}}' {
                                'cache:old|old-id', 'cache:recent|recent-id', 'cache:used|used-id',
                                'generic:current|generic-id', 'generic:obsolete|obsolete-id'
                                return
                            }
                            'ps -a --no-trunc --format {{.Image}}' { 'cache:used'; return }
                            'inspect old-id' { '{"config":{"Env":["artifactUrl=https://bcartifacts.azureedge.net/sandbox/30/old"]}}'; return }
                            'inspect recent-id' { '{"config":{"Env":["artifactUrl=https://bcartifacts.azureedge.net/sandbox/30/recent"]}}'; return }
                            'inspect generic-id' { '{"config":{"Env":[],"Labels":{"maintainer":"Dynamics SMB","tag":"current","osversion":"new"}}}'; return }
                            'inspect obsolete-id' { '{"config":{"Env":[],"Labels":{"maintainer":"Dynamics SMB","tag":"obsolete","osversion":"old"}}}'; return }
                            'image prune -f --filter until=72h' { return }
                            'image prune -f' { return }
                            default {
                                $script:unexpected.Add($call)
                                throw "Unexpected Docker call: $call"
                            }
                        }
                    }
                    . ([scriptblock]::Create($Source))
                    Export-ModuleMember -Function @()
                }
                try {
                    & $module {
                        param($Days, $Variant, $ProductionCall)
                        $settings = @{ cacheKeepDays = $Days }
                        if ($Variant -eq 'legacy') {
                            Flush-ContainerHelperCache -cache 'all,exitedcontainers' -keepDays $Days
                        }
                        else {
                            & ([scriptblock]::Create($ProductionCall))
                        }
                    } $days $variant $productionCall
                    $calls = @(& $module { $script:dockerCalls.ToArray() })
                    $unexpected = @(& $module { $script:unexpected.ToArray() })
                    Assert-Equal $unexpected.Count 0 'Unexpected Docker calls, including swallowed errors'
                    $remainingWholesale = @($wholesale | Where-Object { Test-Path -LiteralPath (Join-Path $helper $_) })
                    if ($regression) {
                        Assert-Equal $remainingWholesale.Count $wholesale.Count 'Negative control must detect all mixed-case cache regressions'
                        $detected = $false
                        try {
                            Assert-Equal $remainingWholesale.Count 0 'All nine selected wholesale caches must be cleared regardless of age'
                        }
                        catch {
                            if ($_.Exception.Message -notlike 'All nine selected wholesale caches*') { throw }
                            $detected = $true
                        }
                        Assert-Equal $detected $true 'The same filesystem assertion must reject the regression'
                        Write-Host "PASS: $scenario - nine retained caches rejected by filesystem assertions."
                        continue
                    }
                    Assert-Equal $remainingWholesale.Count 0 'All nine selected wholesale caches must be cleared regardless of age'
                    Assert-Equal (Test-Path (Join-Path $helper 'compiler\old')) ($variant -eq 'explicit') 'Old compiler directory'
                    Assert-Equal (Test-Path (Join-Path $helper 'compiler\recent')) ($variant -eq 'explicit' -or $days -ne 0) 'Recent compiler directory'
                    foreach ($age in @('old', 'recent')) {
                        $retained = $age -eq 'recent' -and $days -gt 0
                        Assert-Equal (Test-Path (Join-Path $artifacts "sandbox\30\$age")) $retained "$age artifact retention"
                        Assert-Equal (Test-Path (Join-Path $nuget "package\$age")) $retained "$age NuGet retention"
                    }
                    Assert-Equal ($calls -contains 'rm stopped-id -f') ($variant -eq 'legacy') 'Stopped-container removal intent'
                    Assert-Equal (@($calls | Where-Object { $_ -like 'container *' -or $_ -eq 'inspect stopped-id' }).Count) $(if ($variant -eq 'legacy') { 2 } else { 0 }) 'Container enumeration and inspection'
                    Assert-Equal ($calls -contains 'rmi --force old-id') $true 'Expired artifact image removal intent'
                    Assert-Equal ($calls -contains 'rmi --force recent-id') ($days -eq 0) 'Recent artifact image retention'
                    Assert-Equal ($calls -contains 'inspect used-id') $false 'In-use image must not be inspected for deletion'
                    Assert-Equal ($calls -contains 'rmi --force obsolete-id') $true 'Obsolete generic image removal intent'
                    $prune = if ($days) { 'image prune -f --filter until=72h' } else { 'image prune -f' }
                    Assert-Equal (@($calls | Where-Object { $_ -like 'image prune *' }) -join ';') $prune 'Image prune retention arguments'
                    $expectedFiles = @((Join-Path $helper 'unselected.txt'))
                    if ($variant -eq 'explicit') { $expectedFiles += Join-Path $helper 'compiler\old\payload' }
                    if ($variant -eq 'explicit' -or $days -ne 0) { $expectedFiles += Join-Path $helper 'compiler\recent\payload' }
                    if ($days -gt 0) {
                        $expectedFiles += Join-Path $artifacts 'sandbox\30\recent\LastUsed'
                        $expectedFiles += Join-Path $nuget 'package\recent\payload'
                    }
                    $actualFiles = @(Microsoft.PowerShell.Management\Get-ChildItem -LiteralPath $caseRoot -Recurse -File)
                    Assert-Equal (($actualFiles.FullName | Sort-Object) -join ';') (($expectedFiles | Sort-Object) -join ';') 'Exact remaining fixture file set'
                    foreach ($file in $actualFiles) {
                        Assert-Equal (Get-Content -LiteralPath $file.FullName -Raw).Trim() 'fixture' 'Retained file contents'
                    }
                    $results += "$variant keepDays=$days"
                    Write-Host "PASS: $scenario"
                }
                catch {
                    Write-Host "FAIL: $scenario - $($_.Exception.Message)"
                    throw
                }
                finally {
                    Remove-Module $module
                }
            }
        }
    }
    Assert-Equal $results.Count 4 'All real-filesystem A/B cases completed'
    Write-Host "PASS: four A/B cases and mixed-case negative control on PowerShell $($PSVersionTable.PSVersion)."
}
finally {
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $root -Recurse -Force
}
