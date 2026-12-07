#!/bin/bash
# The test sandbox's version of the file tools (cp, rm, mv, mkdir, ...). The sandbox puts one
# symlink per tool into its bin folder; the link's name is the tool and this script runs the
# real one, after checking that no argument names a place outside the sandbox. The kit's scripts
# must reach system places only through sudo, and sudo is a stub in the tests: a call that comes
# here with a system path is a bug, and it is blocked and logged in $GUARD_LOG.
tool=${0##*/}
for a in "$@"; do
  case $a in
    /Library | /Library/* | /System | /System/* | /Applications | /Applications/* \
    | /private | /private/* | /etc | /etc/* | /usr | /usr/* | /opt | /opt/* \
    | /Users | /Users/* | /var | /var/db | /var/db/* | /var/log | /var/log/* \
    | /var/run | /var/run/* | /var/tmp | /var/tmp/* | /var/root | /var/root/*)
      printf '%s %s\n' "$tool" "$*" >> "${GUARD_LOG:-/dev/null}"
      echo "test guard: $tool would touch $a: $*" >&2
      exit 99 ;;
  esac
done
for p in /bin /usr/bin; do
  if [[ -x $p/$tool ]]; then exec "$p/$tool" "$@"; fi
done
echo "test guard: $tool not found" >&2
exit 98
