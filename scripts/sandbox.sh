#!/bin/sh
# One step of a docs build (src/docs.nabi) of an untrusted package, on
# Linux: PACKAGES_DOC_WRAP=scripts/sandbox.sh.
#
#   sandbox.sh net|offline <toolchain>/bin/nabi <args..>  (in the package directory)
#   sandbox.sh --check  (bwrap and prlimit are there and bwrap can run)
#
# The server runs `net` for `nabi deps` (fetch the dependencies into
# NABI_HOME) and `offline` for `nabi doc --sandbox`. Inside, the process
# sees /usr and the toolchain read-only, the job directory (the package
# directory's parent) writable, NABI_HOME writable in `net` and
# read-only in `offline`, a fresh /proc and /tmp and a /dev with null
# and urandom (git's temporary files read it where git has no
# getrandom, as on Ubuntu 24.04): no other file of the machine (not the server's data, its .env or its
# keys), no other process. `net` keeps the network and the files curl
# and git need for it (/etc/ssl, /etc/resolv.conf, ..); `offline` has
# none. Limits: 16 GiB of address space (nabic reserves stacks it does
# not touch), 300 s of CPU, 256 MiB per file written; the server stops
# a step after its own time limit. Real memory needs a cgroup: run the
# service with MemoryMax= in its unit.
#
# Needs bubblewrap and util-linux's prlimit, and unprivileged user
# namespaces: Ubuntu 24.04 needs an AppArmor profile that gives bwrap
# `userns` (nabi-lang/infra installs one); 26.04 ships one,
# bwrap-userns-restrict. PACKAGES_DOC_NABI must be the toolchain's own
# nabi, not the ~/.nabi/bin proxy, so its directory is bound.
set -eu

if [ "${1-}" = --check ]; then
  for t in bwrap prlimit; do
    command -v $t >/dev/null || { echo "no $t" >&2; exit 1; }
  done
  bwrap --unshare-all --ro-bind / / -- /bin/true 2>/dev/null || { echo "bwrap cannot make a sandbox" >&2; exit 1; }
  exit 0
fi
[ $# -ge 2 ] || { echo "usage: sandbox.sh net|offline <toolchain>/bin/nabi <args..>" >&2; exit 2; }
mode=$1
nabi=$2
shift 2
case $(basename "$nabi") in
  nabi) ;;
  *) echo "sandbox.sh: runs a toolchain's nabi, not $nabi" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$nabi")/.." && pwd)
pkg=$(pwd)
job=$(cd .. && pwd)
home=${NABI_HOME:?set NABI_HOME}
[ -d "$home" ] || { echo "sandbox.sh: NABI_HOME=$home is not a directory" >&2; exit 2; }

case $mode in
  net)
    share="--share-net"
    homebind="--bind"
    etc=""
    for f in /etc/resolv.conf /etc/hosts /etc/nsswitch.conf /etc/ssl /etc/ca-certificates /etc/pki /etc/gitconfig; do
      [ -e "$f" ] && etc="$etc --ro-bind $f $f"
    done
    ;;
  offline)
    share=""
    homebind="--ro-bind"
    etc=""
    ;;
  *) echo "sandbox.sh: the mode is net or offline, not $mode" >&2; exit 2 ;;
esac

# shellcheck disable=SC2086 # $share and $etc are lists of words
exec prlimit --as=17179869184 --cpu=300 --fsize=268435456 --core=0 -- \
  bwrap --unshare-all $share --die-with-parent --new-session --clearenv \
    --setenv PATH /usr/bin:/bin --setenv HOME "$job" --setenv TMPDIR "$job/tmp" \
    --setenv NABI_HOME "$home" --setenv NO_COLOR 1 --setenv NABI_INCREMENTAL 0 \
    --setenv NABI_JOBS "${NABI_JOBS:-2}" \
    --ro-bind /usr /usr \
    --ro-bind-try /lib /lib --ro-bind-try /lib64 /lib64 --ro-bind-try /bin /bin \
    --proc /proc --tmpfs /dev --dev-bind /dev/null /dev/null --dev-bind /dev/urandom /dev/urandom --tmpfs /tmp \
    $etc \
    --ro-bind "$root" "$root" \
    $homebind "$home" "$home" \
    --bind "$job" "$job" --chdir "$pkg" \
    -- "$nabi" "$@"
