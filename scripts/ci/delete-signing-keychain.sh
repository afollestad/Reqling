#!/bin/bash
set -euo pipefail

: "${KEYCHAIN_PATH:?}"

# The import made this the default keychain; macOS can stop a later step with a dialog when there is none.
security default-keychain -d user -s login.keychain-db
security list-keychains -d user -s login.keychain-db
security delete-keychain "$KEYCHAIN_PATH"
