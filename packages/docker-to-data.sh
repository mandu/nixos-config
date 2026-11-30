# docker-to-data: move a dev host's Docker data onto its data disk, once.
#
# modules/dev-host-data-disk.nix binds /data/docker onto /var/lib/docker
# before Docker starts, at every boot. A host that ran Docker before it had
# that config (arm-dev) keeps its images on / until they are copied over.
# This copies them and moves Docker, with Docker down only from step 3 to 6:
#
#   1. (--switch FLAKE) build the config with the disk; nothing applied yet
#   2. copy /var/lib/docker/ to /data/docker/ while Docker runs (warm)
#   3. stop docker.socket and docker.service
#   4. copy again, exactly (rsync --delete), now that nothing writes
#   5. (--switch) apply the config; then bind /data/docker onto
#      /var/lib/docker (var-lib-docker.mount)
#   6. start Docker; check every image is there and every container that
#      restarts by itself (always, unless-stopped) runs again
#
# The config is applied only once the copy is exact: from then on every boot
# binds the disk, so a run that stops earlier never leaves a boot to start
# Docker on a partial copy. On a host that has the config already, a boot
# binds whatever /data/docker holds: don't reboot it before a finished run.
#
# Docker's containerd (the image store, snapshots) keeps its state in
# /var/lib/docker/containerd, so it moves with the rest.
#
# Nothing is deleted unless asked. The old data stays on / under the bind
# until --free-old --go, which removes it once Docker runs from the disk.
# --rollback goes back to the old data until the next boot (for good: a
# config without the bind).
#
# Run as root on the host:
#   docker-to-data [--switch FLAKE#NAME] [--allow-stop] [--go]
#   docker-to-data --rollback
#   docker-to-data [--go] --discard-disk-changes   (a move after a rollback)
#   docker-to-data --free-old [--go]

src=/var/lib/docker
dst=/data/docker
# While a move is under way, or after a rollback ("rolled-back" in it): what
# is in $dst is this script's copy, which a run may overwrite.
marker=/data/.docker-to-data
rsync_flags=(-aHAXSx --numeric-ids --delete)

args=("$@")
go=0
allow_stop=0
rollback=0
free_old=0
discard=0
flake=""
system="" # --system PATH: a built system instead of --switch (tests)
while [ $# -gt 0 ]; do
  case "$1" in
    --go) go=1 ;;
    --allow-stop) allow_stop=1 ;;
    --rollback) rollback=1 ;;
    --free-old) free_old=1 ;;
    --discard-disk-changes) discard=1 ;;
    --switch)
      flake="${2:?--switch needs a flake, e.g. github:mandu/nixos-config#dev-arm}"
      shift
      ;;
    --system)
      system="${2:?--system needs a system path}"
      shift
      ;;
    -h | --help)
      sed -n '/^# docker-to-data:/,/^$/s/^# \{0,1\}//p' "$0"
      exit 0
      ;;
    *)
      echo "docker-to-data: unknown argument $1 (see --help)" >&2
      exit 64
      ;;
  esac
  shift
done

say() { echo "docker-to-data: $*"; }
die() {
  echo "docker-to-data: $*" >&2
  exit 1
}

[ "$(id -u)" = 0 ] || die "run as root"
[ -z "$flake" ] || [[ "$flake" == *#* ]] || die "--switch wants FLAKE#NAME, e.g. github:mandu/nixos-config#dev-arm"

on_disk() { findmnt -no SOURCE "$src" 2>/dev/null | grep -q '\[/docker\]$'; }

stop_docker() {
  systemctl stop docker.socket docker.service || return 1
  for _ in $(seq 120); do
    # Docker's own containers' shims (namespace moby), not other containerds'
    # and Docker's own containerd, which writes under $src/containerd
    if [ ! -e /run/docker.pid ] && ! pgrep -f 'containerd-shim.*moby' >/dev/null &&
      ! pgrep -f 'docker/containerd/containerd\.toml' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_docker() { systemctl start docker.socket docker.service; }

wait_docker() {
  for _ in $(seq 120); do
    docker info >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}

# ---- --rollback ----------------------------------------------------------------
if [ "$rollback" = 1 ]; then
  on_disk || die "Docker isn't on the disk: nothing to roll back"
  say "stopping Docker, unbinding $dst, starting Docker on the old data on /"
  if ! stop_docker; then
    start_docker || true
    die "Docker didn't stop; left as it was"
  fi
  systemctl stop var-lib-docker.mount || true
  if on_disk; then
    start_docker || true
    die "$src is still bound (busy? fuser -vm $src); Docker restarted on the disk"
  fi
  # Writes made on the disk since the move stay there; a later --go would
  # overwrite them with the old data only when told to.
  echo rolled-back >"$marker"
  start_docker
  wait_docker || die "Docker didn't come back"
  say "done: Docker runs on the old data until the next boot binds the disk again"
  say "what Docker wrote while on the disk is still in $dst; moving again overwrites it:"
  say "  docker-to-data --go --discard-disk-changes"
  exit 0
fi

# ---- --free-old -------------------------------------------------------------------
if [ "$free_old" = 1 ]; then
  on_disk || die "Docker isn't on the disk: $src is the live data, not old"
  [ ! -e "$marker" ] || die "a move isn't finished ($marker): nothing is old yet"
  mkdir -p /mnt
  m=$(mktemp -d /mnt/docker-to-data.XXXXXX)
  # / alone (no submounts, so not the bind), and private: nothing of this
  # reaches other mount namespaces
  mount --bind / "$m"
  mount --make-private "$m"
  size=$(du -sxh "$m$src" | cut -f1)
  if [ "$go" = 0 ]; then
    umount "$m" && rmdir "$m"
    say "the old data under the bind: $size; dry run, add --go to remove it"
    exit 0
  fi
  say "removing the old data under the bind ($size)"
  find "$m$src" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
  umount "$m" && rmdir "$m"
  say "done; Docker's data is $dst only"
  exit 0
fi

# ---- checks (always) ---------------------------------------------------------
if on_disk; then
  [ ! -e "$marker" ] ||
    die "Docker runs from the disk, but an earlier run didn't finish or was rolled back ($marker; a boot binds the disk): check Docker, then --rollback, or rm $marker if all is well"
  say "already on the disk ($(findmnt -no SOURCE "$src")): nothing to do"
  exit 0
fi
mountpoint -q "$src" && die "$src is a mount, but not the disk's: $(findmnt -no SOURCE "$src")"
mountpoint -q /data || die "/data isn't mounted"
if [ -z "$flake$system" ] && ! systemctl cat var-lib-docker.mount >/dev/null 2>&1; then
  die "this host doesn't have the data-disk config: pass --switch <flake>#<name> (e.g. github:mandu/nixos-config#dev-arm)"
fi
docker info >/dev/null 2>&1 || die "Docker isn't running: nothing to compare against"
root=$(docker info -f '{{.DockerRootDir}}')
[ "$root" = "$src" ] || die "Docker's root is $root, not $src"
if [ -d "$dst" ] && [ -n "$(ls -A "$dst")" ] && [ ! -e "$marker" ]; then
  die "$dst holds something that isn't our copy; look first"
fi
if [ "$(cat "$marker" 2>/dev/null)" = rolled-back ] && [ "$discard" = 0 ]; then
  die "$dst holds what Docker wrote on the disk before a rollback; --discard-disk-changes overwrites it with $src"
fi

say "measuring $src"
need=$(du -sxB1 "$src" | cut -f1)
have=$(df --output=avail -B1 /data | tail -1)
if [ -d "$dst" ]; then have=$((have + $(du -sxB1 "$dst" | cut -f1))); fi
margin=$((need / 20 + 256 * 1024 * 1024)) # 5 % + 256 MiB
[ "$have" -ge $((need + margin)) ] ||
  die "not enough room on /data: $((need >> 30)) GiB to copy, $((have >> 30)) GiB free"
say "$((need >> 30)) GiB to copy, $((have >> 30)) GiB free on /data"

back=()  # containers Docker restarts by itself
stays=() # running containers that stop and stay stopped
classify() {
  back=()
  stays=()
  while read -r name policy; do
    case "$policy" in
      always | unless-stopped) back+=("$name") ;;
      *) stays+=("$name ($policy)") ;;
    esac
  done < <(docker ps -q | xargs -r docker inspect -f '{{slice .Name 1}} {{.HostConfig.RestartPolicy.Name}}' 2>/dev/null)
}
classify
say "come back by themselves: ${back[*]:-none}"
if [ ${#stays[@]} -gt 0 ]; then
  say "stop and stay stopped: ${stays[*]}"
  [ "$allow_stop" = 1 ] || [ "$go" = 0 ] || die "containers would stop for good; wait for them, or pass --allow-stop"
fi
say "units that need Docker stop with it and stay stopped: $(systemctl list-dependencies --reverse --plain docker.service 2>/dev/null | grep -vE 'docker\.(service|socket)|\.target$' | tr -d ' ' | tr '\n' ' ' || true)"

if [ "$go" = 0 ]; then
  [ -n "$flake" ] && say "would build $flake, then apply it while Docker is stopped"
  say "would copy $src/ to $dst/ (rsync ${rsync_flags[*]}), stop Docker, copy again, bind $dst onto $src, start Docker"
  say "dry run: nothing changed; add --go"
  exit 0
fi

# ---- the move -----------------------------------------------------------------
# In a unit of its own, so a dropped ssh session can't stop it with Docker
# down; this shell follows its journal and returns its exit status.
if [ -z "${DOCKER_TO_DATA_UNIT:-}" ]; then
  say "running as the unit docker-to-data; it carries on if this session drops (journalctl -u docker-to-data)"
  journalctl -f -o cat -n 0 -u docker-to-data &
  follow=$!
  rc=0
  systemd-run --unit=docker-to-data --collect --wait --quiet \
    --setenv=PATH="$PATH" --setenv=DOCKER_TO_DATA_UNIT=1 \
    ${DOCKER_TO_DATA_TEST_ABORT:+--setenv=DOCKER_TO_DATA_TEST_ABORT=1} \
    "$0" "${args[@]}" || rc=$?
  sleep 2
  kill "$follow" 2>/dev/null || true
  exit "$rc"
fi
if [ -n "$flake" ]; then
  say "1/6 building ${flake%%#*}#nixosConfigurations.${flake#*#}"
  system=$(nix build --no-link --print-out-paths "${flake%%#*}#nixosConfigurations.${flake#*#}.config.system.build.toplevel")
fi
if [ -n "$system" ]; then
  [ -x "$system/bin/switch-to-configuration" ] || die "$system isn't a NixOS system"
  grep -q '^Where=/var/lib/docker$' "$system/etc/systemd/system/var-lib-docker.mount" 2>/dev/null ||
    die "$system doesn't bind Docker's data onto the disk; nothing changed"
fi

say "2/6 warm copy, Docker running"
install -d -m 0710 "$dst"
[ -e "$marker" ] || echo moving >"$marker"
rc=0
rsync "${rsync_flags[@]}" "$src/" "$dst/" || rc=$?
# 24: files vanished while Docker ran; the exact copy below catches up
[ "$rc" = 0 ] || [ "$rc" = 24 ] || die "warm copy failed (rsync $rc); Docker untouched"
[ -z "${DOCKER_TO_DATA_TEST_ABORT:-}" ] || die "test: stopping after the warm copy"

# what runs now, not at the checks: a task may have started meanwhile
classify
if [ ${#stays[@]} -gt 0 ] && [ "$allow_stop" = 0 ]; then
  die "started since the checks and would stop for good: ${stays[*]}; Docker untouched (the copy in $dst is kept)"
fi
images_before=$(docker image ls -aq --no-trunc | sort -u)

say "3/6 stopping Docker"
if ! stop_docker; then
  start_docker || true
  die "Docker didn't stop cleanly; started it again on $src"
fi

say "4/6 exact copy"
if ! rsync "${rsync_flags[@]}" "$src/" "$dst/"; then
  start_docker
  die "copy failed; Docker started again on $src, unchanged"
fi
echo moving >"$marker" # an exact copy now, whatever it was before

if [ -n "$system" ]; then
  say "5/6 applying $system"
  if ! { nix-env -p /nix/var/nix/profiles/system --set "$system" &&
    "$system/bin/switch-to-configuration" switch; }; then
    if on_disk; then
      # often a unit that has nothing to do with this; the disk holds the
      # exact copy, so carry on to the checks
      say "the switch reported a failure (systemctl --failed), but $dst is bound: going on"
    else
      start_docker || true
      die "the switch failed; Docker started again on $src; the config may be applied, and a boot would bind $dst (an exact copy from before this start): run again before one"
    fi
  fi
fi
say "5/6 binding $dst onto $src"
on_disk || systemctl start var-lib-docker.mount || true
if ! on_disk; then
  start_docker
  [ -z "$system" ] || say "the config is applied: a boot binds $dst, an exact copy from before this start; run again before one"
  die "the bind didn't happen; Docker started again on $src, unchanged"
fi
# from here every boot binds the disk, which holds an exact copy
rm -f "$marker"

say "6/6 starting Docker"
start_docker
wait_docker || die "Docker didn't start on the disk; see journalctl -u docker, then docker-to-data --rollback"
missing=$(comm -23 <(echo "$images_before") <(docker image ls -aq --no-trunc | sort -u))
[ -z "$missing" ] || die "images missing after the move: $missing; docker-to-data --rollback goes back"
for name in "${back[@]}"; do
  for _ in $(seq 120); do
    [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] && break
    sleep 1
  done
  [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" = true ] ||
    die "$name didn't come back; docker-to-data --rollback goes back"
done

say "done: Docker runs from $dst ($(echo "$images_before" | grep -c . || true) images; back: ${back[*]:-none})"
say "the old data is still on /, under the bind; once satisfied: docker-to-data --free-old --go"
