#Requires -Version 7.6

function Repair-Maester22RecommendationDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # Adapt only the reviewed Maester 2.2.0 test in the invocation-owned suite.
  $path = Join-Path $TestsPath 'Maester/Entra/Test-EntraRecommendations.Tests.ps1'
  $file = Get-Item -LiteralPath $path
  if ($file -isnot [IO.FileInfo] -or $file.LinkType) { throw 'assessment.recommendationSourceInvalid' }
  $source = [IO.File]::ReadAllText($path).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $encoding = [Text.UTF8Encoding]::new($false)
  $originalHash = '5EDD5EEF9CA44CFDB8CA3A7E874B412B2659F5C17E7C3AF08D1799E29F5F294D'
  $patchedHash = 'BD3B2FD04B09FFACC9E6B510E7D2F4D4F8BD792E86ECA18E1D0BD94BA3075487'
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source)))
  if ($hash -cne $originalHash) { throw 'assessment.recommendationSourceUnrecognized' }
  $beforeDiscovery = @'
BeforeDiscovery {
    try {
        $EntraRecommendationsResponse = Invoke-MtGraphRequest -DisableCache -ApiVersion beta -RelativeUri 'directory/recommendations?$expand=impactedResources' -OutputType Hashtable
        $EntraRecommendations = @($EntraRecommendationsResponse.value)
        Write-Verbose "Found $($EntraRecommendations.Count) Entra recommendations"
    } catch {
        Write-Verbose 'Authentication needed. Please call Connect-MgGraph.'
    }
}
'@
  $afterDiscovery = @'
BeforeDiscovery {
    $environment = (Get-MgContext -ErrorAction Stop).Environment
    if ($environment -isnot [string] -or [string]::IsNullOrWhiteSpace($environment)) {
        throw 'assessment.recommendationEndpointInvalid'
    }
    $endpoint = (Get-MgEnvironment -Name $environment -ErrorAction Stop).GraphEndpoint
    $graph = $null
    if ($endpoint -isnot [string] -or -not [uri]::TryCreate($endpoint, [UriKind]::Absolute, [ref]$graph) -or
        $graph.Scheme -cne 'https' -or $graph.UserInfo -or $graph.Query -or $graph.Fragment -or $graph.AbsolutePath -cne '/') {
        throw 'assessment.recommendationEndpointInvalid'
    }
    $path = '/beta/directory/recommendations'
    $uri = [uri]::new($graph, $path + '?$expand=impactedResources')
    $seenPages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $seenIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $EntraRecommendations = @(
        do {
            if ($seenPages.Count -ge 256) { throw 'assessment.recommendationPageLimit' }
            if (-not $seenPages.Add($uri.AbsoluteUri)) { throw 'assessment.recommendationPageRepeated' }
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
            if ($page -isnot [Collections.IDictionary] -or $page['value'] -isnot [array]) {
                throw 'assessment.recommendationResponseInvalid'
            }
            foreach ($recommendation in $page['value']) {
                if ($recommendation -isnot [Collections.IDictionary] -or
                    $recommendation['id'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['id']) -or
                    -not $seenIds.Add($recommendation['id']) -or
                    $recommendation['displayName'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['displayName']) -or
                    $recommendation['status'] -isnot [string] -or
                    [string]::IsNullOrWhiteSpace($recommendation['status'])) {
                    throw 'assessment.recommendationRecordInvalid'
                }
                $recommendation
            }
            $next = $page['@odata.nextLink']
            $uri = $null
            if ($page.Contains('@odata.nextLink') -and
                ($next -isnot [string] -or -not [uri]::TryCreate($next, [UriKind]::Absolute, [ref]$uri) -or
                 $uri.Scheme -cne 'https' -or $uri.Authority -ine $graph.Authority -or
                 $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -cne $path)) {
                throw 'assessment.recommendationContinuationInvalid'
            }
        } while ($uri)
    )
}
'@
  $source = $source.Replace($beforeDiscovery, $afterDiscovery).Replace(
    '-ForEach $EntraRecommendations {', '-ForEach $EntraRecommendations -AllowNullOrEmptyForEach {')
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source))) -cne $patchedHash) {
    throw 'assessment.recommendationPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllText($path, $source, $encoding)
}
