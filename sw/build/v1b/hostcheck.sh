#!/bin/sh
# ASCII-only helper: build + run the SCOPE_HOST_TEST selftest (WSL gcc).
set -u
cd /mnt/d/work/ees331_scope2 || exit 1
rm -f /tmp/host_cc.log /tmp/host_run.log
gcc -std=c99 -Os -Wall -Wextra -Wshadow -DSCOPE_HOST_TEST -Isw/ps \
    sw/ps/scope_v1.c -o sw/build/v1b/scope_v1_host 2> /tmp/host_cc.log
rc=$?
echo "cc_rc=$rc"
echo "cc_warning_lines=$(wc -l < /tmp/host_cc.log)"
if [ "$rc" -ne 0 ]; then cat /tmp/host_cc.log; exit 1; fi
./sw/build/v1b/scope_v1_host > /tmp/host_run.log 2>&1
echo "run_rc=$?"
echo "ok_lines=$(grep -c 'ok   ' /tmp/host_run.log)"
echo "fail_lines=$(grep -c 'FAIL' /tmp/host_run.log)"
tail -n 1 /tmp/host_run.log
