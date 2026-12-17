#!/usr/bin/env bash
set -euo pipefail
RG=rg-monitorit
APP=monitorit-rahimah

az monitor log-analytics workspace create -g $RG -n law-monitorit
WS=$(az monitor log-analytics workspace show -g $RG -n law-monitorit --query id -o tsv)
APP_ID=$(az webapp show -g $RG -n $APP --query id -o tsv)

az monitor diagnostic-settings create --name to-law --resource $APP_ID --workspace $WS \
  --logs '[{"category":"AppServiceHTTPLogs","enabled":true},{"category":"AppServiceConsoleLogs","enabled":true}]' \
  --metrics '[{"category":"AllMetrics","enabled":true}]'

az monitor metrics alert create -g $RG -n http-5xx --scopes $APP_ID \
  --condition "total Http5xx > 5" --window-size 5m --evaluation-frequency 1m \
  --description "More than 5 server errors in 5 minutes"
