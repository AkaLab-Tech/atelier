#!/usr/bin/env bash
#
# env-pathspec-from-file, part d (#770 section B, split in #834): unresolvable
# list files allowed when no env file is dirty, the -C / cd forms, unreadable and
# env-named list files, and the wrapped forms. Body in
# lib/env-pathspec-from-file-common.sh.
#
# Run:  hooks/tests/env-pathspec-from-file-d.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

PART=d
# shellcheck source=lib/env-pathspec-from-file-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/env-pathspec-from-file-common.sh"
