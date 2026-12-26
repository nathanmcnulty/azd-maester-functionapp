#Requires -Version 7.6
# Candidate package checks only. These are never tenant controls.
Describe 'Function candidate package integrity' {
  It 'FUNCTION.3001: The packaged native catalog matches the reviewed Maester release' {
    (Get-FileHash -LiteralPath "$PSScriptRoot/../../../Modules/Maester/3.0.0/Maester.TestCatalog.json" -Algorithm SHA256).Hash |
      Should -BeExactly 'DC4546EECD832CA249893D7FF64211AA89FFCF7DB6FEF7194CB0300964AAED0A'
  }
  It 'FUNCTION.3002: The packaged HTML template matches the reviewed Maester release' {
    (Get-FileHash -LiteralPath "$PSScriptRoot/../../../Modules/Maester/3.0.0/assets/ReportTemplate.html" -Algorithm SHA256).Hash |
      Should -BeExactly '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22'
  }
}
