#!/usr/bin/env bash
#
# permission-code-exec-narrowing, part a (#811, split in #834): the static matrix
# (template, permission diff, PLAN.md), the hook registration, the allowed shape
# and its effective-config checks. Body in
# lib/permission-code-exec-narrowing-common.sh.
#
# Run:  hooks/tests/permission-code-exec-narrowing-a.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

PART=a
# shellcheck source=lib/permission-code-exec-narrowing-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/permission-code-exec-narrowing-common.sh"
