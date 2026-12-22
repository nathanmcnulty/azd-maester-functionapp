#Requires -Version 7.6

function Repair-Maester22MdiDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  $ErrorActionPreference = 'Stop'
  # Patch only the reviewed Maester 2.2.0 test in the invocation-owned copy.
  $mdi = 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
  $original = '178842316bd94c8ef400a0a7f3a64ad8f04664c84085bdd46ae49ec8d8983395'
  $effective = 'd4e096e224a5bc36ea2423b504744f3e440cb5b725f2a49c2b07f594376aa276'
  $mdiPath = Join-Path $TestsPath $mdi
  $file = Get-Item -LiteralPath $mdiPath
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -gt 1MB) { throw 'assessment.mdiSourceInvalid' }
  $bytes = [IO.File]::ReadAllBytes($mdiPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $original) {
    throw 'assessment.mdiSourceUnrecognized'
  }
  $encoding = [Text.UTF8Encoding]::new($false)
  $mdiSource = $encoding.GetString($bytes)

  # Invoke-MtGraphRequest enumerates value, so its output cannot distinguish a
  # successful empty collection from an absent response. Read the same Graph
  # resource as HTTP, keeping paging and the populated test body.
  $mdiDiscovery = @'
BeforeDiscovery {
    function Stop-MdiDiscovery([string]$Reason) {
        Write-Host "custom.mdiDiagnostic reason=$Reason"
        throw "custom.mdi.$Reason"
    }

    try {
        $environment = (Get-MgContext -ErrorAction Stop).Environment
        if ($environment -isnot [string] -or [string]::IsNullOrWhiteSpace($environment)) { throw 'invalidGraphEnvironment' }
        $graphEndpoint = (Get-MgEnvironment -Name $environment -ErrorAction Stop).GraphEndpoint
        $endpoint = $null
        if ($graphEndpoint -isnot [string] -or -not [uri]::TryCreate($graphEndpoint, [UriKind]::Absolute, [ref]$endpoint) -or
            $endpoint.Scheme -cne 'https' -or $endpoint.UserInfo -or $endpoint.Query -or
            $endpoint.Fragment -or $endpoint.AbsolutePath -cne '/') { throw 'invalidGraphEndpoint' }
        $path = '/beta/security/identities/healthIssues'
        $uri = [uri]::new($endpoint, $path)
    } catch {
        Stop-MdiDiscovery 'graphContext'
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $MdiAllHealthIssues = [System.Collections.Generic.List[object]]::new()
    do {
        if ($seen.Count -ge 256) { Stop-MdiDiscovery 'pageLimit' }
        if (-not $seen.Add($uri.AbsoluteUri)) { Stop-MdiDiscovery 'invalidNextLink' }
        $httpStatus = $null
        try {
            $response = Invoke-MgGraphRequest -Method GET -Uri $uri -Headers @{ ConsistencyLevel = 'eventual' } `
                -OutputType HttpResponseMessage -StatusCodeVariable httpStatus -SkipHttpErrorCheck -Verbose:$false -Debug:$false -ErrorAction Stop
        } catch [System.Net.Http.HttpRequestException], [System.OperationCanceledException], [System.TimeoutException] {
            Stop-MdiDiscovery 'transport'
        } catch {
            if ($_.CategoryInfo.Category -eq 'AuthenticationError') { Stop-MdiDiscovery 'sdkAuthentication' }
            Stop-MdiDiscovery 'request'
        }
        try {
            # The SDK can return a string for text/plain even in raw response mode.
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $httpStatus = [int]$response.StatusCode }
            $reason = switch ($httpStatus) {
                200 { $null }
                401 { 'http401' }
                403 { 'http403' }
                404 { 'http404' }
                429 { 'http429' }
                { $_ -ge 500 -and $_ -le 599 } { 'http5xx' }
                $null { 'missingResponse' }
                default { 'httpUnexpected' }
            }
            if ($reason) { Stop-MdiDiscovery $reason }
            if ($response -isnot [System.Net.Http.HttpResponseMessage]) { Stop-MdiDiscovery 'invalidResponseType' }
            try { $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
            catch { Stop-MdiDiscovery 'responseRead' }
            $document = $null
            try {
                $document = [System.Text.Json.JsonDocument]::Parse($body)
                $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                if ($document.RootElement.ValueKind -eq [System.Text.Json.JsonValueKind]::Object) {
                    foreach ($property in $document.RootElement.EnumerateObject()) {
                        if (-not $keys.Add($property.Name)) { throw 'ambiguousCollection' }
                    }
                }
                $page = ConvertFrom-Json -InputObject $body -AsHashtable -NoEnumerate -ErrorAction Stop
            } catch { Stop-MdiDiscovery 'invalidJson' }
            finally { if ($document) { $document.Dispose() } }
        } finally {
            if ($response -is [System.Net.Http.HttpResponseMessage]) { $response.Dispose() }
        }
        if ($page -isnot [System.Collections.IDictionary] -or $page.Contains('error') -or $page['value'] -isnot [array]) {
            Stop-MdiDiscovery 'invalidCollection'
        }
        foreach ($issue in $page['value']) {
            if ($issue -isnot [System.Collections.IDictionary] -or
                $issue['displayName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['displayName']) -or
                $issue['status'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['status']) -or
                $issue['severity'] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue['severity'])) {
                Stop-MdiDiscovery 'invalidIssue'
            }
            $MdiAllHealthIssues.Add($issue)
        }
        $next = $null
        if ($page.Contains('@odata.nextLink') -and
            ($page['@odata.nextLink'] -isnot [string] -or
             -not [uri]::TryCreate($page['@odata.nextLink'], [UriKind]::Absolute, [ref]$next) -or
             $next.Scheme -cne 'https' -or $next.Authority -ine $endpoint.Authority -or
             $next.AbsolutePath -cne $path -or $next.UserInfo -or $next.Fragment)) {
            Stop-MdiDiscovery 'invalidNextLink'
        }
        $uri = $next
    } while ($uri)

'@
  $mdiEmpty = @'
if ($MdiAllHealthIssues.Count -eq 0) {
    Write-Host 'custom.mdiDiagnostic reason=confirmedEmpty'
    Describe "Defender for Identity health issues" -Tag "Maester", "Defender", "MDI", "MT.1059" {
        It "MT.1059: MDI Health Issues - empty collection" -Tag "MT.1059" {
            Add-MtTestResultDetail -SkippedBecause Custom -SkippedCustomReason 'Microsoft Graph returned an empty Defender for Identity health issues collection.'
        }
    }
}
'@
  $bodyStart = $mdiSource.IndexOf('    $MdiHealthIssues =', [StringComparison]::Ordinal)
  $crlf = "`r`n"
  $mdiBody = $mdiSource.Substring($bodyStart).Replace('-ForEach $MdiHealthIssuesGrouped {',
    '-ForEach $MdiHealthIssuesGrouped -AllowNullOrEmptyForEach:($MdiAllHealthIssues.Count -eq 0) {')
  $mdiSource = $mdiDiscovery.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf + $mdiBody +
    $crlf + $mdiEmpty.Replace("`r`n", "`n").Replace("`n", $crlf) + $crlf

  $patched = $encoding.GetBytes($mdiSource)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($patched)) -ine $effective) {
    throw 'assessment.mdiPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllBytes($mdiPath, $patched)
}
