#!/usr/bin/env bash
#
# block-gh-api-write, part b (#812, split in #834): groups F through L3. Body in
# lib/block-gh-api-write-common.sh.
#
# Run:  hooks/tests/block-gh-api-write-b.test.sh
# Exit: 0 = all assertions pass, 1 = at least one failed.

PART=b
# shellcheck source=lib/block-gh-api-write-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/block-gh-api-write-common.sh"
