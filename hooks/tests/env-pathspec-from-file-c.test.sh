#!/usr/bin/env bash
#
# env-pathspec-from-file, part c (#770 section B, split in #834): git commit
# --pathspec-from-file and the no-false-positive guard. Body in
# lib/env-pathspec-from-file-common.sh.
#
# Run:  hooks/tests/env-pathspec-from-file-c.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

PART=c
# shellcheck source=lib/env-pathspec-from-file-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/env-pathspec-from-file-common.sh"
