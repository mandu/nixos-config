# docker-to-data: move a dev host's Docker data onto its data disk, once.
#
# modules/dev-host-data-disk.nix binds /data/docker onto /var/lib/docker
# before Docker starts, but never under a running Docker. A host that ran
# Docker before it had the disk (arm-dev) keeps its images on / until they
# are copied over. This copies them and moves Docker, with Docker down only
# for the last copy:
#
#   1. (--switch FLAKE) apply the config while Docker runs; the switch
#      leaves Docker alone (tests/dev-host-data-disk.nix)
#   2. copy /var/lib/docker/ to /data/docker/ while Docker runs (warm)
#   3. stop docker.socket and docker.service
#   4. copy again, exactly (rsync --delete), now that nothing writes
#   5. bind /data/docker onto /var/lib/docker (var-lib-docker.mount)
#   6. start Docker; check every image is there and every container that
#      restarts by itself (always, unless-stopped) runs again
#
# Docker's containerd (the image store, snapshots) keeps its state in
# /var/lib/docker/containerd, so it moves with the rest.
#
# Nothing is deleted. The old data stays on / under the bind mount until
# someone removes it after checking (printed at the end). Without --go it
# only checks and prints the plan. --rollback goes back to the old data
# until the next boot (for good: revert the config).
#
# Run as root on the host: docker-to-data [--switch FLAKE] [--allow-stop] [--go]

src=/var/lib/docker
dst=/data/docker
marker=/data/.docker-to-data # a copy of ours is in $dst: resume, don't refuse
rsync_flags=(-aHAXSx --numeric-ids --delete)

go=0
allow_stop=0
rollback=0
flake=""
while [ $# -gt 0 ]; do
  case "$1" in
    --go) go=1 ;;
    --allow-stop) allow_stop=1 ;;
    --rollback) rollback=1 ;;
    --switch)
      flake="${2:?--switch needs a flake, e.g. github:mandu/nixos-config#dev-arm}"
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

on_disk() { findmnt -no SOURCE "$src" 2>/dev/null | grep -q '\[/docker\]$'; }

stop_docker() {
  systemctl stop docker.socket docker.service
  for _ in $(seq 120); do
    if [ ! -e /run/docker.pid ] && ! pgrep -f containerd-shim >/dev/null; then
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

if [ "$rollback" = 1 ]; then
  on_disk || die "Docker isn't on the disk: nothing to roll back"
  say "stopping Docker, unbinding $dst, starting Docker on the old data on /"
  stop_docker || die "Docker didn't stop"
  systemctl stop var-lib-docker.mount
  if on_disk; then
    start_docker
    die "$src is still bound; Docker restarted on the disk"
  fi
  start_docker
  touch "$marker" # $dst is still our copy: a later --go refreshes it
  wait_docker || die "Docker didn't come back"
  say "done: Docker runs on the old data until the next boot binds the disk again"
  say "for good: switch to a config without modules/dev-host-data-disk.nix's bind; the copy in $dst is kept"
  exit 0
fi

# ---- checks (always) ---------------------------------------------------------
if on_disk; then
  say "already on the disk ($(findmnt -no SOURCE "$src")): nothing to do"
  exit 0
fi
mountpoint -q "$src" && die "$src is a mount, but not the disk's: $(findmnt -no SOURCE "$src")"
mountpoint -q /data || die "/data isn't mounted"
if [ -z "$flake" ] && ! systemctl cat var-lib-docker.mount >/dev/null 2>&1; then
  die "this host doesn't have the data-disk config: pass --switch <flake> (e.g. github:mandu/nixos-config#dev-arm)"
fi
docker info >/dev/null 2>&1 || die "Docker isn't running: nothing to compare against"
root=$(docker info -f '{{.DockerRootDir}}')
[ "$root" = "$src" ] || die "Docker's root is $root, not $src"
if [ -d "$dst" ] && [ -n "$(ls -A "$dst")" ] && [ ! -e "$marker" ]; then
  die "$dst holds something that isn't our copy; look first"
fi

say "measuring $src"
need=$(du -sxB1 "$src" | cut -f1)
have=$(df --output=avail -B1 /data | tail -1)
if [ -d "$dst" ]; then have=$((have + $(du -sxB1 "$dst" | cut -f1))); fi
margin=$((need / 20 + 2 * 1024 * 1024 * 1024)) # 5 % + 2 GiB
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
  done < <(docker ps -q | xargs -r docker inspect -f '{{slice .Name 1}} {{.HostConfig.RestartPolicy.Name}}')
}
classify
say "come back by themselves: ${back[*]:-none}"
if [ ${#stays[@]} -gt 0 ]; then
  say "stop and stay stopped: ${stays[*]}"
  [ "$allow_stop" = 1 ] || [ "$go" = 0 ] || die "containers would stop for good; wait for them, or pass --allow-stop"
fi

if [ "$go" = 0 ]; then
  [ -n "$flake" ] && say "would apply $flake (nixos-rebuild switch) while Docker runs"
  say "would copy $src/ to $dst/ (rsync ${rsync_flags[*]}), stop Docker, copy again, bind $dst onto $src, start Docker"
  say "dry run: nothing changed; add --go"
  exit 0
fi

# ---- the move -----------------------------------------------------------------

if [ -n "$flake" ]; then
  say "1/6 applying $flake"
  nixos-rebuild switch --flake "$flake"
  systemctl cat var-lib-docker.mount >/dev/null 2>&1 || die "$flake has no var-lib-docker.mount; nothing else changed"
  docker info >/dev/null 2>&1 || die "Docker stopped during the switch; look before going on"
fi

say "2/6 warm copy, Docker running"
install -d -m 0710 "$dst"
touch "$marker"
rc=0
rsync "${rsync_flags[@]}" "$src/" "$dst/" || rc=$?
# 24: files vanished while Docker ran; the exact copy below catches up
[ "$rc" = 0 ] || [ "$rc" = 24 ] || die "warm copy failed (rsync $rc); Docker untouched"

# what runs now, not at the checks: a task may have started meanwhile
classify
if [ ${#stays[@]} -gt 0 ] && [ "$allow_stop" = 0 ]; then
  die "started since the checks and would stop for good: ${stays[*]}; Docker untouched (the copy in $dst is kept)"
fi
images_before=$(docker image ls -aq --no-trunc | sort -u)

say "3/6 stopping Docker"
if ! stop_docker; then
  start_docker
  die "Docker didn't stop cleanly; started it again on $src"
fi

say "4/6 exact copy"
if ! rsync "${rsync_flags[@]}" "$src/" "$dst/"; then
  start_docker
  die "copy failed; Docker started again on $src, unchanged"
fi

say "5/6 binding $dst onto $src"
systemctl start var-lib-docker.mount || true
if ! on_disk; then
  systemctl stop var-lib-docker.mount 2>/dev/null || true
  start_docker
  die "the bind didn't happen; Docker started again on $src, unchanged"
fi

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
rm -f "$marker"

say "done: Docker runs from $dst ($(echo "$images_before" | grep -c . || true) images; back: ${back[*]:-none})"
say "the old data is still on /, under the bind; once satisfied, to free it:"
say "  mkdir -p /mnt/rootfs && mount --bind / /mnt/rootfs && rm -rf /mnt/rootfs$src/* && umount /mnt/rootfs"
