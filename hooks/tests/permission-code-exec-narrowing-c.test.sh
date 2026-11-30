#!/usr/bin/env bash
#
# permission-code-exec-narrowing, part c (#811, split in #834): text that only
# mentions compose and read-only subcommands, the docker-env skill's own command
# lines, prose that still blocks, fail closed, the time budget, and docker or jq
# absent. Body in lib/permission-code-exec-narrowing-common.sh.
#
# Run:  hooks/tests/permission-code-exec-narrowing-c.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

PART=c
# shellcheck source=lib/permission-code-exec-narrowing-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/permission-code-exec-narrowing-common.sh"
