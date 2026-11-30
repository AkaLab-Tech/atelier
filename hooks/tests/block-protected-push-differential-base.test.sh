#!/usr/bin/env bash
#
# #808 differential, base corpus — the #194 / #195 / #35 matrix
# (block-protected-push.test.sh) run against the pinned pre-#808 baseline. See
# hooks/tests/lib/bpp-differential-common.sh for the property asserted.
#
# Holds the fixture-provenance check (the only part that does).
#
# Run:  hooks/tests/block-protected-push-differential-base.test.sh
# Exit: 0 = all assertions pass, 1 = failure.

# shellcheck source=lib/bpp-differential-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-differential-common.sh"

echo "#808 differential — base matrix versus the pinned pre-#808 baseline"
bpp_diff_locate_baseline 1
bpp_diff_make_wrapper
bpp_diff_run_corpus "$REPO_ROOT/hooks/tests/block-protected-push.test.sh"
bpp_diff_analyse 30 22 0
bpp_diff_finish base
