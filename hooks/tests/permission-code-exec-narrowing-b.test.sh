#!/usr/bin/env bash
#
# permission-code-exec-narrowing, part b (#811, split in #834): anything that is
# not exactly the allowed shape is blocked, container-creating subcommands, and
# the expansion / alias / function / absolute-path probes. Body in
# lib/permission-code-exec-narrowing-common.sh.
#
# Run:  hooks/tests/permission-code-exec-narrowing-b.test.sh
# Exit: 0 = all assertions passed, 1 = at least one failed.

PART=b
# shellcheck source=lib/permission-code-exec-narrowing-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/permission-code-exec-narrowing-common.sh"
