[CmdletBinding(DefaultParameterSetName = 'Publish')]
param(
    [Parameter(Mandatory)][string]$PackageDirectory,
    [Parameter(Mandatory, ParameterSetName = 'Publish')][string]$Version,
    [Parameter(Mandatory, ParameterSetName = 'PullRequest')][switch]$PackForPullRequest,
    [string]$BaselineSource = 'https://api.nuget.org/v3/index.json',
    [Parameter(Mandatory)][string]$ApprovalsPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-BaselineContent([uri]$Uri, [string]$Description) {
    try {
        (Invoke-WebRequest -Uri $Uri -MaximumRedirection 0 -TimeoutSec 30).Content.TrimStart([char]0xfeff)
    }
    catch {
        throw "Cannot fetch $Description from the baseline source."
    }
}

function Get-LatestStableVersion([string]$Path, [string]$Id, [NuGet.Versioning.NuGetVersion]$Before) {
    $versions = Get-BaselineContent "$Path/index.json" "$Id version list" | ConvertFrom-Json
    $latest = $versions.versions | ForEach-Object { [NuGet.Versioning.NuGetVersion]::Parse($_) } |
        Where-Object { -not $_.IsPrerelease -and ($null -eq $Before -or $_ -lt $Before) } |
        Sort-Object -Descending | Select-Object -First 1
    if (-not $latest) {
        $limit = if ($null -ne $Before) { " below $Before" }
        throw "$Id has no stable baseline$limit."
    }
    return $latest
}

function Get-BaselinePackageIds([string]$BaselineVersion) {
    # The tagged release solution includes standalone packages absent from the umbrella nuspec.
    $root = Join-Path $PSScriptRoot '..'
    foreach ($tag in $BaselineVersion, "v$BaselineVersion") {
        git -C $root show-ref --verify --quiet "refs/tags/$tag"
        if ($LASTEXITCODE -ne 0) { continue }
        $solution = git --no-pager -C $root show "refs/tags/${tag}:FastMoq-Release.sln"
        if ($LASTEXITCODE -ne 0) { throw "Cannot read the release solution at tag $tag." }
        $ids = @($solution | ForEach-Object {
            if ($_ -match '^Project\("[^"]+"\) = "(?<id>[^"]+)", "[^"]+\.csproj",') { $Matches.id }
        })
        if ('FastMoq' -notin $ids) { throw "Missing FastMoq in the release solution at tag $tag." }
        return $ids
    }
    throw "Cannot find the release tag for baseline $BaselineVersion."
}

function Test-ApprovedAddition([string]$Key, [string]$Description) {
    $approval = $approvedKeys[$Key]
    if (-not $approval) { return $false }
    $summary.Add("  APPROVED $Description - $($approval.reason)")
    $approvedKeys.Remove($Key)
    return $true
}

function Add-UnapprovedChange([string]$Message) {
    $errors.Add("$Message Set `"version`" in scripts/package-dependency-approvals.json to the upcoming release version and record the approval there.")
}

function Read-Package([System.IO.FileInfo]$File) {
    $zip = [IO.Compression.ZipFile]::OpenRead($File.FullName)
    try {
        $entries = @($zip.Entries | Where-Object FullName -Match '^[^/]+\.nuspec$')
        if ($entries.Count -ne 1) {
            throw "Expected one nuspec in $($File.Name)."
        }
        $reader = [IO.StreamReader]::new($entries[0].Open())
        try {
            $spec = [xml]$reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
        foreach ($entry in $zip.Entries) {
            $path = $entry.FullName.Replace('\', '/')
            if (-not $path.EndsWith('/') -and $path -match '^(build|buildTransitive|buildMultiTargeting)/|\.(props|targets)$') {
                $id = $spec.package.metadata.id
                $description = "$id build asset '$path'"
                if (-not (Test-ApprovedAddition "$id | buildAsset | $path" $description)) {
                    Add-UnapprovedChange "Unapproved $description."
                }
            }
        }
        return $spec
    }
    finally {
        $zip.Dispose()
    }
}

function Get-Contract([xml]$Spec, [string]$PackageVersion, [switch]$CheckPolicy) {
    $entries = @{}
    $metadata = $Spec.package.metadata
    foreach ($group in $metadata.SelectNodes("*[local-name()='dependencies']/*[local-name()='group']")) {
        $tfm = $group.GetAttribute('targetFramework')
        $entries.Add("$tfm | dependency group", @{ Tfm = $tfm; Kind = 'dependencyGroup'; Name = ''; Value = 'present' })
    }
    foreach ($dep in $metadata.SelectNodes("*[local-name()='dependencies']//*[local-name()='dependency']")) {
        $tfm = $dep.ParentNode.GetAttribute('targetFramework')
        $name = $dep.GetAttribute('id')
        $range = $dep.GetAttribute('version')
        if ($name -match '^FastMoq(?:\.|$)') {
            if ($CheckPolicy -and $range -cne $PackageVersion) {
                $errors.Add("$($metadata.id) $tfm must reference $name $PackageVersion (found '$range').")
            }
            if ($range -ceq $PackageVersion) {
                $range = '<package version>'
            }
        }
        elseif ($CheckPolicy -and -not ($metadata.id -ieq 'FastMoq.Provider.Moq' -and $name -ieq 'Moq')) {
            if ($range.Contains('*') -or [NuGet.Versioning.VersionRange]::Parse($range).HasUpperBound) {
                $errors.Add("$($metadata.id) $tfm declares a floating version, exact pin or upper bound for $name ('$range').")
            }
        }
        $include = (($dep.GetAttribute('include').ToLowerInvariant() -split '\s*,\s*' | Sort-Object -Unique) -join ',')
        $exclude = (($dep.GetAttribute('exclude').ToLowerInvariant() -split '\s*,\s*' | Sort-Object -Unique) -join ',')
        $entries.Add("$tfm | dependency | $name", @{ Tfm = $tfm; Kind = 'dependency'; Name = $name; Range = $range; Value = "$range (include: $include; exclude: $exclude)" })
    }
    foreach ($reference in $metadata.SelectNodes("*[local-name()='frameworkReferences']/*[local-name()='group']/*[local-name()='frameworkReference']")) {
        $tfm = $reference.ParentNode.GetAttribute('targetFramework')
        $name = $reference.GetAttribute('name')
        $entries.Add("$tfm | framework reference | $name", @{ Tfm = $tfm; Kind = 'frameworkReference'; Name = $name; Value = 'present' })
    }
    if ($CheckPolicy -and $metadata.id -iin 'FastMoq.Web', 'FastMoq.Provider.Moq') {
        $tfms = @($entries.Values.Tfm | Sort-Object -Unique)
        if ($tfms.Count -eq 0) {
            $errors.Add("$($metadata.id) declares no target frameworks.")
        }
        foreach ($tfm in $tfms) {
            if ($metadata.id -ieq 'FastMoq.Web') {
                $angle = $metadata.SelectSingleNode("*[local-name()='dependencies']/*[@targetFramework='$tfm']/*[translate(@id,'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz')='anglesharp']")
                if (-not $angle -or [NuGet.Versioning.VersionRange]::Parse($angle.GetAttribute('version')).MinVersion -lt [NuGet.Versioning.NuGetVersion]::Parse('1.5.0')) {
                    $errors.Add("FastMoq.Web $tfm must declare AngleSharp >= 1.5.0.")
                }
            }
            else {
                $moq = $entries["$tfm | dependency | Moq"]
                if (-not $moq -or $moq.Range -cne '[4.18.4]') {
                    $errors.Add("FastMoq.Provider.Moq $tfm must declare exactly Moq [4.18.4].")
                }
            }
        }
    }
    return $entries
}

$summary = [Collections.Generic.List[string]]::new()
$errors = [Collections.Generic.List[string]]::new()
$summary.Add('### Package dependency diff')
$summary.Add('')
$summary.Add('```text')
try {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $sdk = dotnet --version
    $sdkPath = dotnet --list-sdks | ForEach-Object {
        if ($_ -match "^$([regex]::Escape($sdk)) \[(.+)\]$") { Join-Path $Matches[1] $sdk }
    }
    Add-Type -Path (Join-Path $sdkPath 'NuGet.Versioning.dll')
    $approvals = Get-Content -LiteralPath $ApprovalsPath -Raw | ConvertFrom-Json

    $index = Get-BaselineContent $BaselineSource 'the service index' | ConvertFrom-Json
    $resource = $index.resources | Where-Object { $_.'@type' -eq 'PackageBaseAddress/3.0.0' } | Select-Object -First 1
    if (-not $resource) { throw 'Baseline source does not expose a NuGet package base address.' }
    $base = $resource.'@id'.TrimEnd('/')
    $ignoreApprovals = $false
    if ($PackForPullRequest) {
        $baseline = Get-LatestStableVersion "$base/fastmoq" 'FastMoq'
        $release = [NuGet.Versioning.NuGetVersion]::Parse($approvals.version)
        if ($release -le $baseline) {
            $summary.Add("NOTICE: Approvals version $($approvals.version) is already published; approvals are ignored.")
            $ignoreApprovals = $true
            $release = [NuGet.Versioning.NuGetVersion]::new($baseline.Major, $baseline.Minor, ($baseline.Patch + 1))
        }
    }
    else {
        $release = [NuGet.Versioning.NuGetVersion]::Parse($Version)
        $baseline = Get-LatestStableVersion "$base/fastmoq" 'FastMoq' $release
    }
    $versionLabel = $release.ToNormalizedString()
    $baselineVersion = $baseline.ToNormalizedString()
    $summary[0] = "### Package dependency diff for $versionLabel"
    $baselineIds = @(Get-BaselinePackageIds $baselineVersion)

    $approvedKeys = @{}
    if (-not $ignoreApprovals -and ($PackForPullRequest -or $approvals.version -ceq $versionLabel)) {
        foreach ($change in $approvals.changes) {
            if ([string]::IsNullOrWhiteSpace($change.reason)) { throw 'Each approval must include a reason.' }
            if ($change.kind -ceq 'newPackage') {
                $approvedKeys.Add("$($change.package) | newPackage", $change)
                continue
            }
            if ($change.kind -ceq 'buildAsset') {
                $approvedKeys.Add("$($change.package) | buildAsset | $($change.name)", $change)
                continue
            }
            foreach ($tfm in $change.targetFrameworks) {
                $approvedKeys.Add("$($change.package) | $tfm | $($change.kind) | $($change.name)", $change)
            }
        }
    }

    if ($PackForPullRequest) {
        $solution = Join-Path (Split-Path -Parent $PSScriptRoot) 'FastMoq-Release.sln'
        dotnet pack $solution -c Release -o $PackageDirectory "/p:PackageVersion=$versionLabel"
        if ($LASTEXITCODE -ne 0) { throw "Packing FastMoq $versionLabel failed (exit $LASTEXITCODE)." }
    }

    $packages = @{}
    foreach ($file in Get-ChildItem -LiteralPath $PackageDirectory -Filter '*.nupkg' -File | Sort-Object Name) {
        $spec = Read-Package $file
        $id = $spec.package.metadata.id
        if ($spec.package.metadata.version -cne $versionLabel) {
            $errors.Add("$id must be packed as $versionLabel, not $($spec.package.metadata.version).")
        }
        $packages.Add($id, (Get-Contract $spec $versionLabel -CheckPolicy))
    }
    foreach ($id in $baselineIds) {
        if (-not $packages.ContainsKey($id)) { $errors.Add("Missing baseline package $id.") }
    }
    foreach ($id in ($packages.Keys | Sort-Object)) {
        if ($id -notin $baselineIds) {
            if (-not (Test-ApprovedAddition "$id | newPackage" "new package $id")) {
                Add-UnapprovedChange "Unapproved new package $id."
            }
            continue
        }
        $path = "$base/$($id.ToLowerInvariant())"
        $previousLabel = if ($PackForPullRequest -or $id -ieq 'FastMoq') {
            $baselineVersion
        }
        else {
            (Get-LatestStableVersion $path $id $release).ToNormalizedString()
        }
        [xml]$baselineSpec = Get-BaselineContent "$path/$previousLabel/$($id.ToLowerInvariant()).nuspec" "$id $previousLabel nuspec"
        if ($baselineSpec.package.metadata.id -ine $id -or $baselineSpec.package.metadata.version -cne $previousLabel) {
            throw "Baseline nuspec identity does not match $id $previousLabel."
        }
        $before = Get-Contract $baselineSpec $previousLabel
        $after = $packages[$id]
        $summary.Add("${id}: $previousLabel -> $versionLabel")
        $changed = $false
        foreach ($key in ((@($before.Keys) + @($after.Keys)) | Sort-Object -Unique)) {
            $old = if ($before.ContainsKey($key)) { $before[$key].Value }
            $new = if ($after.ContainsKey($key)) { $after[$key].Value }
            if ($old -ceq $new) { continue }
            $changed = $true
            $entry = if ($after.ContainsKey($key)) { $after[$key] } else { $before[$key] }
            $approvalKey = "$id | $($entry.Tfm) | $($entry.Kind) | $($entry.Name)"
            $diff = "$key`: '$($old ?? '<absent>')' -> '$($new ?? '<absent>')'"
            $approval = $approvedKeys[$approvalKey]
            if ($approval -and $approval.before -ceq $old -and $approval.after -ceq $new) {
                $summary.Add("  APPROVED $diff - $($approval.reason)")
                $approvedKeys.Remove($approvalKey)
            }
            else {
                Add-UnapprovedChange "$id unapproved change: $diff"
                $summary.Add("  UNAPPROVED $diff")
            }
        }
        if (-not $changed) { $summary.Add('  No dependency changes.') }
    }
    foreach ($key in $approvedKeys.Keys) { $errors.Add("Approval did not match a change: $key") }
}
catch {
    $errors.Add($_.Exception.Message)
}
finally {
    foreach ($failure in $errors) { $summary.Add("ERROR: $failure") }
    $summary.Add('```')
    $summary | Write-Output
    if ($env:GITHUB_STEP_SUMMARY) { $summary | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY }
}
if ($errors.Count -gt 0) { exit 1 }
