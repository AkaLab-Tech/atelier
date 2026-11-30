#!/usr/bin/env bash
#
# env-pathspec-from-file, part a (#770 section B, split in #834): the lib helpers
# (env_pathspec_file_opt / nul_opt / entries / env_dirty_env_files) and the
# readable list file cases. Body in lib/env-pathspec-from-file-common.sh.
#
# Run:  hooks/tests/env-pathspec-from-file-a.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

PART=a
# shellcheck source=lib/env-pathspec-from-file-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/env-pathspec-from-file-common.sh"
