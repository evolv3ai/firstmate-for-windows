#!/usr/bin/env bash
# Shared stand-in for an agent process in tests that need a real, long-running
# process whose name is an agent's.
#
# Such a test names the process by reaching one executable through a symlink
# called `pi` or `claude`, so the target must not dispatch on its own argv[0].
# The host's `sleep` used to qualify, but a multicall coreutils `sleep` (uutils
# or busybox) resolves its applet from argv[0]: reached through a symlink named
# after an agent it refuses to run and exits at once, so no agent-named process
# exists. A copied platform binary is no substitute either; it fails code
# signing on macOS arm64.

# fm_test_standin_survives <path>: true when <path> is still running shortly
# after it was started.
fm_test_standin_survives() {  # <path>
  local pid
  "$1" 60 >/dev/null 2>&1 &
  pid=$!
  sleep 0.2
  kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 1; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# fm_test_standin_binary <dir>: print the path of an executable under <dir> that
# keeps running for ten minutes under any name it is linked as. It is a spinner
# built with the host C compiler, or the host's `sleep` when that demonstrably
# survives the rename. Returns nonzero, printing nothing, when the host offers
# neither.
fm_test_standin_binary() {  # <dir>
  local dir=$1 cc sleep_bin
  mkdir -p "$dir" || return 1
  cc=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
  if [ -n "$cc" ] &&
    printf '%s\n' '#include <unistd.h>' 'int main(void){int i;for(i=0;i<600;i++)sleep(1);return 0;}' > "$dir/standin.c" &&
    "$cc" -o "$dir/standin" "$dir/standin.c" 2>/dev/null &&
    fm_test_standin_survives "$dir/standin"; then
    printf '%s\n' "$dir/standin"
    return 0
  fi
  rm -f "$dir/standin"
  sleep_bin=$(command -v sleep) || return 1
  ln -s "$sleep_bin" "$dir/standin" 2>/dev/null || return 1
  fm_test_standin_survives "$dir/standin" || return 1
  printf '%s\n' "$dir/standin"
}
