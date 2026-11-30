#!/usr/bin/env bash
#
# permission-code-exec-narrowing, part d (#811, split in #834): linked worktrees
# (boundary and directory tracking), config fields on the allowed shape, and the
# decision log. Body in lib/permission-code-exec-narrowing-common.sh.
#
# Run:  hooks/tests/permission-code-exec-narrowing-d.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

PART=d
# shellcheck source=lib/permission-code-exec-narrowing-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/permission-code-exec-narrowing-common.sh"
