#!/usr/bin/env bash
# scripts/deploy.sh against a stand-in for the host: `ssh` runs the command here, with a directory in
# place of / and the shell options of a login shell, and nixos-rebuild prints and exits as told.
#
# Wrong changes this catches: a refused or failed switch reported as done, because the exit code is that
# of the filter behind nixos-rebuild; a switch reported as failed because every line of it was filtered;
# a claim about the boot default that a failed activation makes false.
set -euo pipefail
script="$1"
work="$(mktemp -d)"
export HOST_ROOT="$work/host"
mkdir -p "$work/bin" "$work/repo/scripts" "$work/repo/hosts/terra" "$work/repo/keys" "$HOST_ROOT/etc/phylactery" "$HOST_ROOT/root" "$HOST_ROOT/run"
cp "$script" "$work/repo/scripts/deploy.sh"
echo '{"disk1":"/dev/x"}' > "$HOST_ROOT/etc/phylactery/disks.json"
echo '{ }' > "$HOST_ROOT/etc/phylactery/site.nix"
echo 'ssh-ed25519 AAAA test' > "$work/repo/keys/admin.pub"
ln -s /nix/store/x-nixos-system-terra "$HOST_ROOT/run/current-system"

{ echo "#!$BASH"; cat <<'S'; } > "$work/bin/ssh"
command="$2"
for d in root etc run; do command="${command//\/$d\//$HOST_ROOT/$d/}"; done
exec bash -c "$command"
S
{ echo "#!$BASH"; cat <<'S'; } > "$work/bin/nixos-rebuild"
echo "$*" > "$HOST_ROOT/called"
printf '%b' "$SAYS" >&2
exit "$EXITS"
S
printf '#!%s\necho 26.05.test\n' "$BASH" > "$work/bin/nixos-version"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"

cases=0 failed=0
wrong() { echo "FAIL [$name]: $1"; sed 's/^/    | /' "$work/out"; failed=1; }
# deploy NAME EXIT-OF-NIXOS-REBUILD WHAT-IT-SAYS
deploy() {
  name="$1" cases=$((cases + 1)) rc=0
  EXITS="$2" SAYS="$3" bash "$work/repo/scripts/deploy.sh" > "$work/out" 2>&1 || rc=$?
  [ "$rc" = "$2" ] || wrong "exit $rc, nixos-rebuild's was $2"
  grep -qxF "switch --flake .#terra-x86_64-linux" "$HOST_ROOT/called" || wrong "nixos-rebuild was called with: $(cat "$HOST_ROOT/called")"
  if [ "$2" = 0 ]; then
    grep -q "Now running" "$work/out" || wrong "a switch that went through is not reported as such"
    if grep -q FAILED "$work/out"; then wrong "FAILED after a switch that went through"; fi
  else
    grep -q "FAILED: nixos-rebuild switch exited $2" "$work/out" || wrong "the failure is not named"
    if grep -qE "Now running|boot default" "$work/out"; then wrong "says more than is known"; fi
  fi
}

deploy "went through" 0 'building the system configuration...\ncopying path /nix/store/a\nactivating the configuration...\n'
grep -q "activating the configuration" "$work/out" || wrong "its output is missing"
if grep -qE "^(copying path|building )" "$work/out"; then wrong "the lines of the copy are there"; fi
deploy "refused by the check before a switch" 1 'copying path /nix/store/a\nphylactery-sb-rekey: new Secure Boot keys are on their way\n'
grep -q "new Secure Boot keys are on their way" "$work/out" || wrong "the reason is missing"
deploy "every line filtered" 0 'building the system configuration...\n'
deploy "failed with every line filtered" 1 'building the system configuration...\n'
deploy "activated, and a unit failed" 4 'warning: the following units failed: x.service\n'

[ "$failed" = 0 ] || exit 1
echo "PASS: deploy.sh, $cases cases"
