#!/usr/bin/env bash
# Google Play is not an hconsole distribution channel.
set -Eeuo pipefail

printf 'ERROR: Google Play staging is unavailable for hconsole.\n' >&2
exit 1
