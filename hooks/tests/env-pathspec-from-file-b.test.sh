#!/usr/bin/env bash
#
# env-pathspec-from-file, part b (#770 section B, split in #834): stdin, process
# substitution and missing list files are refused when an env file is dirty. Body
# in lib/env-pathspec-from-file-common.sh.
#
# Run:  hooks/tests/env-pathspec-from-file-b.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

PART=b
# shellcheck source=lib/env-pathspec-from-file-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/env-pathspec-from-file-common.sh"
