#!/usr/bin/env bash
#
# #808 differential, hardening corpus part A
# (block-protected-push-hardening-a.test.sh) against the pinned pre-#808
# baseline. See hooks/tests/lib/bpp-differential-common.sh for the property
# asserted.
#
# Run:  hooks/tests/block-protected-push-differential-hardening-a.test.sh
# Exit: 0 = all assertions pass, 1 = failure.

# shellcheck source=lib/bpp-differential-common.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/bpp-differential-common.sh"

echo "#808 differential — hardening part A versus the pinned pre-#808 baseline"
bpp_diff_locate_baseline 0
bpp_diff_make_wrapper
bpp_diff_run_corpus "$REPO_ROOT/hooks/tests/block-protected-push-hardening-a.test.sh"
bpp_diff_analyse 180 40 1
bpp_diff_finish hardening-a
