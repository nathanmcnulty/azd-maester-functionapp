@export()
func maesterResourceSuffix(resourceGroupId string, environmentName string) string => toLower(uniqueString(resourceGroupId, environmentName))

@export()
func maesterFunctionName(suffix string) string => 'func-maester-${substring(suffix, 0, 12)}'
