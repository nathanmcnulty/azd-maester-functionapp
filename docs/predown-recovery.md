# Resume Function teardown after partial role cleanup

This procedure applies to legacy environments. If predown reports managed
ownership evidence, preserve the records and use the reviewed ownership
workflow for the selected environment.

The predown hook attempts the existing cleanup steps before reporting any
tracked role deletion failure. Some assignments may already be gone. A later
DELETE can return 404 for an ID still tracked in the local environment.

1. Work from the Function repository and use the same explicit azd environment
   throughout. Compare the selected environment, subscription, tenant and
   Function managed identity against the private setup summary and deployment
   records. Keep the original tracked lists and failure output privately.
2. Verify each affected assignment with an authorized read-only provider
   session. For Azure RBAC, use the full assignment resource ID and its
   subscription. For Teams Reader, use the directory role assignment ID and
   tenant. For Exchange, use the assignment ID under the exact Function
   managed identity service principal in that tenant. A DELETE 404, access
   denial, or ambiguous read leaves the assignment unconfirmed.
3. Remove only IDs whose absence was established by the authoritative read.
   Keep all remaining IDs in the corresponding JSON array. The keys are
   `AZURE_ROLE_ASSIGNMENT_IDS`, `TEAMS_READER_ROLE_ASSIGNMENT_IDS`, and
   `EXO_APPROLE_ASSIGNMENT_IDS`. Resolve any still-present assignment through
   approved cleanup. If none of a list's original IDs remain after review,
   use `[]`.
4. Update and read back the selected local list. For example, after reviewing
   the Teams Reader array, use these PowerShell commands with the actual
   environment and reviewed JSON. Start from a shell outside azd hooks. Check
   each CLI command succeeds and compare the environment, subscription, and
   Function principal with the private deployment record before editing the
   list. Preserve the original array privately and confirm the readback differs
   only by the reviewed IDs.

   ```powershell
   $environment = '<exact-environment>'
   $key = 'TEAMS_READER_ROLE_ASSIGNMENT_IDS'
   azd env get-value AZURE_ENV_NAME -e $environment
   azd env get-value AZURE_SUBSCRIPTION_ID -e $environment
   azd env get-value FUNCTION_APP_MI_PRINCIPAL_ID -e $environment
   azd env get-value $key -e $environment
   $reviewedJson = '["<remaining-tracked-id>"]'
   azd env set $key $reviewedJson -e $environment
   azd env get-value $key -e $environment
   ```

5. After resolving any remaining uncertainty, resume your approved `azd down`
   command with `-e` set to that same environment. The hook reads the remaining
   tracked IDs for that environment. It leaves the local lists in operator
   control. Verify final absence separately.

[Azure Developer CLI environment commands](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/reference#azd-env)
