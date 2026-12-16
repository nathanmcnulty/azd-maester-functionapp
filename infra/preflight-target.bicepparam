using none
import { maesterResourceSuffix, maesterFunctionName } from './resource-names.bicep'

param functionAppName = maesterFunctionName(maesterResourceSuffix(
  readEnvironmentVariable('MAESTER_PREFLIGHT_RESOURCE_GROUP_ID'),
  readEnvironmentVariable('MAESTER_PREFLIGHT_ENVIRONMENT_NAME')
))
