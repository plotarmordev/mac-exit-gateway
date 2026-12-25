#!/bin/bash
# The sandbox of test-setup.sh: a copy of the kit, the stand-ins, and a closed PATH in which
# only the stand-ins and a few read-only macOS tools exist. Sourced by test-setup.sh, which
# sets KIT_SRC (the kit) and WORK (a private temporary folder) first.

source "$KIT_SRC/tests/stubs.sh"

kit_copy() {  # <destination>: the kit without .git, .env, rendered/ and build output
  mkdir -p "$1"
  ( cd "$KIT_SRC" && tar --exclude=./.git --exclude=./rendered --exclude=./.env --exclude=./.env.tmp \
      --exclude=./gw-watch/target -cf - . ) | tar -C "$1" -xf -
}

# sandbox <name>: a fresh $T with repo/ (the copy), home/, tmp/, sim/ (the state of the
# stubs), bin/ and sudobin/ (the stand-ins), brew/ (what Homebrew would install).
sandbox() {
  local t d
  T=$WORK/$1
  rm -rf "$T"
  mkdir -p "$T/repo" "$T/home" "$T/tmp" "$T/sim" "$T/bin" "$T/sudobin" "$T/brew/bin" "$T/brew/opt/rustup/bin"
  kit_copy "$T/repo"
  make_stubs "$T/bin" "$T/sudobin"
  for t in cp mv rm mkdir chmod touch ln rmdir chown install; do ln -s "$KIT_SRC/tests/guard.sh" "$T/bin/$t"; done
  for t in sh cat sed awk grep cut tr sort head tail wc date stat mktemp find uname readlink dirname basename env python3 plutil shasum tar; do   # sleep: see make_stubs
    for d in /bin /usr/bin; do
      if [[ -x $d/$t ]]; then ln -s "$d/$t" "$T/bin/$t"; break; fi
    done
  done
  : > "$T/stub.log"; : > "$T/stub-mut.log"; : > "$T/guard.log"
}

# installed: what Homebrew would have put in place (the stand-ins, behind the brew paths).
installed() {
  ln -sf "$T/bin/limactl" "$T/brew/bin/limactl"
  ln -sf "$T/bin/zig" "$T/brew/bin/zig"
  ln -sf "$T/bin/cargo" "$T/brew/opt/rustup/bin/cargo"
  ln -sf "$T/bin/rustc" "$T/brew/opt/rustup/bin/rustc"
  ln -sf "$T/bin/tailscale" "$T/brew/bin/tailscale"
  ln -sf "$T/bin/tailscaled" "$T/brew/bin/tailscaled"
}

answers() { printf '%s\n' "$@" > "$T/stdin"; }   # what the friend types, one line per answer

# kit <script> <args...>: runs one of the kit's scripts in the sandbox, with the Terminal's
# own bash (3.2). Its output is in $T/all, the calls it made in $T/stub.log. Every run is a new
# Terminal: `sudo -n` fails until the script has asked for the password.
kit() {
  local script=$1
  shift
  local in=/dev/null
  [[ -r $T/stdin ]] && in=$T/stdin
  : > "$T/sim/no_ticket"
  env -i PATH="$T/bin" HOME="$T/home" TMPDIR="$T/tmp" LANG=en_US.UTF-8 TERM=dumb \
    T="$T" SIM="$T/sim" BIN="$T/bin" SUDOBIN="$T/sudobin" KIT="$T/repo" \
    STUB_LOG="$T/stub.log" STUB_MUT="$T/stub-mut.log" GUARD_LOG="$T/guard.log" \
    MAC_EXIT_GATEWAY_TS_APP="$T/sim/Tailscale.app" \
    /bin/bash "$T/repo/$script" "$@" < "$in" > "$T/out" 2> "$T/err"
  RC=$?
  cat "$T/out" "$T/err" > "$T/all"
}

# ---- checks ---------------------------------------------------------------------------------
PASSED=0 FAILED=0 NOTES=0
note() { printf '  [NOTE] %s\n' "$*"; NOTES=$(( NOTES + 1 )); }
chk() {  # <name> <condition command...>
  local name=$1
  shift
  if "$@"; then PASSED=$(( PASSED + 1 ))
  else
    FAILED=$(( FAILED + 1 ))
    printf '  FAIL   %s\n' "$name"
    if [[ -n ${VERBOSE:-} && -n ${T:-} && -r $T/all ]]; then printf '%s\n' "    ----- what the script said (last lines) -----" >&2; tail -12 "$T/all" | sed 's/^/    /' >&2; fi
  fi
}
# Predicates over the sandbox ($T).
out_has()   { grep -qF -- "$1" "$T/all"; }
out_lacks() { ! grep -qF -- "$1" "$T/all"; }
log_has()   { grep -qF -- "$1" "$T/stub.log"; }
log_lacks() { ! grep -qF -- "$1" "$T/stub.log"; }
log_count() { [[ $(grep -cF -- "$1" "$T/stub.log") == "$2" ]]; }   # <pattern> <n>
log_line_count() { [[ $(grep -cxF -- "$1" "$T/stub.log") == "$2" ]]; }   # a whole call, <n> times
mut_size()  { wc -c < "$T/stub-mut.log" | tr -d ' '; }
same_mut()  { [[ $(mut_size) == "$1" ]]; }   # no changing call since the size was taken
log_order() {  # each pattern is first found after the line where the previous one was found
  local line=${LOG_FROM:-0} p n
  for p in "$@"; do
    n=$(awk -v s="$line" -v p="$p" 'NR > s && index($0, p) { print NR; exit }' "$T/stub.log")
    if [[ -z $n ]]; then return 1; fi
    line=$n
  done
}
# clean: nothing changed: no changing call was made and no real tool was stopped by the guard.
clean() { [[ ! -s $T/stub-mut.log && ! -s $T/guard.log ]]; }
guarded() { [[ ! -s $T/guard.log ]]; }
# leaks <url> <secret>: either shows up in the script's output or in any logged call.
leaks() { grep -qF -e "$1" -e "$2" "$T/all" "$T/stub.log" "$T/stub-mut.log" 2>/dev/null; }
rc_is()    { [[ $RC == "$1" ]]; }
mode_is()  { [[ $(stat -f %Lp "$2" 2>/dev/null) == "$1" ]]; }      # <mode> <path>
file_has() { [[ -f $2 ]] && grep -qF -- "$1" "$2"; }               # <text> <file>
file_lacks() { [[ -f $2 ]] && ! grep -qF -- "$1" "$2"; }
no_token() { ! grep -rqF -- '{{' "$T/repo/rendered"; }
r()        { echo "$T/repo/rendered/$1"; }
env_has()   { grep -qxF -- "$1" "$T/repo/.env"; }
env_lacks() { ! grep -qF -- "$1" "$T/repo/.env"; }
# The secret the stand-in for openssl makes: the first 32 bytes of an arithmetic row.
test_secret() { local i s=''; for (( i = 0; i < 32; i++ )); do s+=$(printf '%02x' $(( (i * 7 + 3) % 256 ))); done; echo "$s"; }
# yaml_ok <file>: parses as YAML (when PyYAML is here)
yaml_ok() { python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$1" 2>/dev/null; }
# yaml_get <python expr over d> <file>
yaml_get() { python3 -c 'import sys, yaml; d = yaml.safe_load(open(sys.argv[2])); print(eval(sys.argv[1]))' "$1" "$2" 2>/dev/null; }
# lima_validates <rendered lima yaml> <rendered networks.yaml>: Lima's own validator, read-only,
# against a private LIMA_HOME (no VM, and ~/.lima is not touched).
lima_validates() {
  local h=$WORK/lima-home
  rm -rf "$h"; mkdir -p "$h/_config"; cp "$2" "$h/_config/networks.yaml"
  LIMA_HOME="$h" "$REAL_LIMACTL" --tty=false validate "$1" >/dev/null 2>&1
}
