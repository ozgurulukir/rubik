& ruby "$PSScriptRoot/rubik" @args
if ($null -eq $LASTEXITCODE) { exit 1 }
exit $LASTEXITCODE
