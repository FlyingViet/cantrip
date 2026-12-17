# Workflow Index

| File | Purpose |
|------|---------|
| `ci.yml` | Fast push & PR checks for Cantrip host, cross-platform contracts, and linter rules |
| `gateway-windows.yml` | Typecheck, test, TLS-PSK smoke-test, and package unified Cantrip for Windows (`Clients/CantripGatewayMac/windows/`); publish GitHub releases for `windows-vX.Y.Z` tags |
| `ios-testflight.yml` | Manual: archive Cantrip Agent (`Clients/CantripIOS`) on the self-hosted Mac and upload it to TestFlight, or reserve a build number only for a local archive |
