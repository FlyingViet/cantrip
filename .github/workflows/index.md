# Workflow Index

| File | Purpose |
|------|---------|
| `ci.yml` | Fast push & PR checks for Cantrip host, cross-platform contracts, and linter rules |
| `ci-rerun-unassigned.yml` | Re-run only the `ci.yml` jobs that never got a GitHub-hosted runner, on main's newest run, at most 4 times (`Scripts/ci-rerun-unassigned.py`). Jobs that started keep their result |
| `cantrip-witness.yml` | Test the witness-only voter (`Witness/`), build it for Linux and Windows, start its container image on amd64 and arm64; kept as artifacts, nothing published |
| `gateway-windows.yml` | Typecheck, test, TLS-PSK smoke-test, and package unified Cantrip for Windows (`Clients/CantripGatewayMac/windows/`); publish GitHub releases for `windows-vX.Y.Z` tags |
| `ios-testflight.yml` | Manual: archive Cantrip Agent (`Clients/CantripIOS`) on the self-hosted Mac and upload it to TestFlight, or reserve a build number only for a local archive |
