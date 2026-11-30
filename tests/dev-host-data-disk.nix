# The dev-host data disk (modules/dev-host-data-disk.nix) in VMs, with a disk
# that looks like a Hetzner volume to the guest: a QEMU scsi-hd with vendor
# HC, product Volume, so udev sees ID_SERIAL=0HC_Volume_<serial> (Hetzner's
# volumes show as scsi-0HC_Volume_<id>). Run: nix build .#checks.<system>.dev-host-data-disk
{ pkgs, lib, ... }:

let
  # an image to move: busybox, serving /srv over HTTP (like arm-dev's
  # registry, with its data on the disk)
  probe = pkgs.dockerTools.buildLayeredImage {
    name = "probe";
    tag = "1";
    contents = [ pkgs.busybox ];
    config.Cmd = [ "httpd" "-f" "-p" "8080" "-h" "/srv" ];
  };
  base = {
    virtualisation.docker.enable = true;
    environment.systemPackages = [ pkgs.curl ];
    # a user like the dev hosts' one, whose zsh reads /etc/zshenv
    programs.zsh.enable = true;
    users.users.dev = {
      isNormalUser = true;
      uid = 1000;
      shell = pkgs.zsh;
    };
    virtualisation.memorySize = 1536;
    virtualisation.diskSize = 2048;
    # Hetzner's hosts have no KVM: under TCG, more vCPUs, cheap pointer
    # authentication on ARM (QEMU's default is slow to emulate), and time
    # for devices to show up (udev can take minutes on a busy host; the
    # waits below are long for the same reason).
    virtualisation.cores = 4;
    boot.kernelParams = [ "systemd.default_device_timeout_sec=900" ];
    # As on Hetzner, where the root disk is virtio-scsi too: a volume is seen
    # from the initrd on, not when udev loads the driver late in the boot.
    boot.initrd.kernelModules = [ "virtio_scsi" ];
    # the bus Hetzner's volumes sit on, before any disk on it
    virtualisation.qemu.options = lib.mkBefore (
      [ "-device virtio-scsi-pci,id=scsi0" ]
      ++ lib.optional pkgs.stdenv.hostPlatform.isAarch64 "-cpu max,pauth-impdef=on"
    );
  };
  # A volume at boot: the image is made by the test before the VM starts,
  # in the VM's state dir (qemu runs there).
  atBoot = serial: [
    "-drive if=none,id=vol,format=raw,file=vol.img"
    "-device scsi-hd,drive=vol,bus=scsi0.0,vendor=HC,product=Volume,serial=${toString serial}"
  ];
in
{
  name = "dev-host-data-disk";

  nodes = {
    # No disk at boot; one is attached while Docker runs.
    plain = {
      imports = [ base ../modules/dev-host-data-disk.nix ];
    };
    # arm-dev's path: running, Docker up on /, the disk attached and
    # mounted by hand before the config; then a switch to that config, and
    # docker-to-data moves Docker's data onto the disk.
    late = {
      imports = [ base ];
      virtualisation.qemu.options = atBoot 4712;
      specialisation.disk.configuration.imports = [ ../modules/dev-host-data-disk.nix ];
    };
    # Booting with the disk.
    booted = {
      imports = [ base ../modules/dev-host-data-disk.nix ];
      virtualisation.qemu.options = atBoot 4713;
    };
  };

  testScript = ''
    import shutil
    import subprocess

    def volume(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "wb") as f:
            f.truncate(1024 * 1024 * 1024)
        subprocess.run(["${pkgs.e2fsprogs}/bin/mkfs.ext4", "-q", "-F", str(path)], check=True)

    def diagnose(m):
        for c in [
            "udevadm info --query=property --name=/dev/sda | grep -E 'ID_SERIAL|ID_BUS|DEVLINKS|SYSTEMD|TAGS|DEVTYPE'",
            "ls -l /dev/rc-data /dev/disk/by-id/",
            "systemctl status --no-pager data.mount 'dev-rc\\x2ddata.device' rc-data.service rc-data-dirs.service var-lib-docker.mount",
            "journalctl -b -o short-monotonic --no-pager -u data.mount -u rc-data -u rc-data-dirs -u var-lib-docker.mount -u docker.service | grep -v dockerd | tail -30",
            "systemctl list-jobs --no-pager",
            "journalctl -b --no-pager | grep -iE 'rc-data|rc.x2ddata|data.mount|sda|fsck' | tail -40",
            "cat /etc/udev/rules.d/99-local.rules",
        ]:
            print(c)
            print(m.execute(c)[1])

    def wait_mounted(m, path):
        try:
            m.wait_until_succeeds(f"mountpoint -q {path}", timeout=600)
        except Exception:
            diagnose(m)
            raise

    def claude_tmpdir(m, env=""):
        # what a session rc starts now would get: a new zsh, as the user
        return m.succeed(
            f"runuser -u dev -- env {env} zsh -c 'echo ''${{CLAUDE_CODE_TMPDIR:-unset}}'"
        ).strip()

    def docker_pid(m):
        return m.succeed("systemctl show -p MainPID --value docker.service").strip()

    def docker_on_disk(m):
        # Docker's data is the volume's /docker
        try:
            m.succeed("findmnt -no SOURCE /var/lib/docker | grep -q '/dev/sd.\\[/docker\\]'")
        except Exception:
            diagnose(m)
            raise
        m.succeed("docker volume create probe")
        m.succeed("test -d /data/docker/volumes/probe")

    with subtest("no disk: nothing mounted, nothing waits, nothing failed"):
        plain.wait_for_unit("multi-user.target")
        plain.wait_for_unit("docker.service", timeout=1800)
        plain.fail("mountpoint -q /data")
        plain.fail("mountpoint -q /var/lib/docker")
        plain.succeed("test \"$(systemctl show -p ActiveState --value data.mount)\" = inactive")
        plain.succeed("test -z \"$(systemctl list-units --failed --plain --no-legend)\"")
        assert claude_tmpdir(plain) == "unset", "no disk: /tmp, as before"

    with subtest("attached while Docker runs: /data mounts, Docker is left alone"):
        pid = docker_pid(plain)
        # a session already running, started before the disk came
        plain.succeed("runuser -u dev -- zsh -c 'exec sleep 1000' >/dev/null 2>&1 &")
        img = plain.state_dir / "hot.img"
        volume(img)
        plain.send_monitor_command(f"drive_add 0 if=none,id=hot,format=raw,file={img}")
        plain.send_monitor_command("device_add scsi-hd,drive=hot,bus=scsi0.0,vendor=HC,product=Volume,serial=4711")
        plain.wait_until_succeeds("test -e /dev/disk/by-id/scsi-0HC_Volume_4711", timeout=600)
        wait_mounted(plain, "/data")
        plain.succeed("test \"$(readlink -f /dev/rc-data)\" = \"$(readlink -f /dev/disk/by-id/scsi-0HC_Volume_4711)\"")
        plain.wait_for_unit("rc-data-dirs.service")
        plain.succeed("test \"$(stat -c %a /data/docker)\" = 710")
        plain.succeed("test \"$(stat -c %a /data/tmp)\" = 1777")
        # new sessions: on the disk, where Claude can make its own folder
        assert claude_tmpdir(plain) == "/data/tmp", claude_tmpdir(plain)
        assert claude_tmpdir(plain, "CLAUDE_CODE_TMPDIR=/elsewhere") == "/elsewhere"
        plain.succeed("runuser -u dev -- install -d -m 700 /data/tmp/claude-1000")
        plain.succeed("test \"$(stat -c %U:%a /data/tmp/claude-1000)\" = dev:700")
        # the running one keeps its environment
        plain.fail("tr '\\0' '\\n' < /proc/$(pgrep -u dev -x sleep)/environ | grep -q CLAUDE_CODE_TMPDIR")
        plain.fail("mountpoint -q /var/lib/docker")
        assert docker_pid(plain) == pid, "Docker restarted"

    with subtest("Docker idle: the documented steps move it to the disk"):
        plain.succeed("test -z \"$(docker ps -q)\"")
        plain.succeed("systemctl stop docker.socket docker.service")
        plain.succeed("systemctl start var-lib-docker.mount docker.socket docker.service")
        docker_on_disk(plain)
        plain.shutdown()

    def serves(m, text):
        m.wait_until_succeeds(f"curl -fsS http://127.0.0.1:5075/ | grep -qx {text}", timeout=300)

    disk_system = "/run/current-system/specialisation/disk"

    with subtest("disk first, mounted by hand, Docker running on /"):
        volume(late.state_dir / "vol.img")
        late.wait_for_unit("docker.service", timeout=1800)
        late.wait_until_succeeds("test -e /dev/disk/by-id/scsi-0HC_Volume_4712", timeout=600)
        late.fail("test -e /dev/rc-data")
        late.succeed("mkdir -p /data && mount /dev/disk/by-id/scsi-0HC_Volume_4712 /data")
        # what arm-dev runs: a registry-like container that comes back by
        # itself, serving data from the disk; a task that doesn't
        late.succeed("mkdir -p /data/srv && echo hello > /data/srv/index.html")
        late.succeed("docker load -i ${probe}")
        late.succeed("docker run -d --name reg --restart unless-stopped -p 127.0.0.1:5075:8080 -v /data/srv:/srv probe:1")
        late.succeed("docker exec reg sh -c 'echo layer > /layer'")
        late.succeed("docker volume create before")
        late.succeed("docker run --rm -v before:/v probe:1 sh -c 'echo vol > /v/f'")
        late.succeed("docker run -d --name task probe:1 sleep 100000")
        serves(late, "hello")
        late.fail("systemctl cat var-lib-docker.mount")
        pid = docker_pid(late)

    def untouched(m):
        assert docker_pid(m) == pid, "Docker restarted"
        m.fail("mountpoint -q /var/lib/docker")
        # no config yet that would bind the disk at a boot
        m.fail("systemctl cat var-lib-docker.mount")

    with subtest("docker-to-data: a dry run, a refusal, an abort after the warm copy"):
        late.fail("docker-to-data 2>&1")  # no config, none given
        print(late.succeed(f"docker-to-data --system {disk_system} 2>&1"))
        out = late.fail(f"docker-to-data --go --system {disk_system} 2>&1")
        print(out)
        assert "task (no)" in out, out
        untouched(late)
        late.succeed("test -z \"$(ls -A /data/docker 2>/dev/null)\"")
        out = late.fail(f"DOCKER_TO_DATA_TEST_ABORT=1 docker-to-data --go --allow-stop --system {disk_system} 2>&1")
        print(out)
        untouched(late)
        late.succeed("test \"$(cat /data/.docker-to-data)\" = moving")
        late.succeed("test -d /data/docker/containerd")

    def moved(m):
        docker_on_disk(m)
        serves(m, "hello")
        assert m.succeed("docker exec reg cat /layer").strip() == "layer"
        assert m.succeed("docker run --rm -v before:/v probe:1 cat /v/f").strip() == "vol"
        m.succeed("test \"$(docker inspect -f '{{.State.Running}}' task)\" = false")

    def old_data(m):
        m.succeed("mkdir -p /mnt/rootfs && mount --bind / /mnt/rootfs")
        try:
            return m.succeed("ls -A /mnt/rootfs/var/lib/docker").split()
        finally:
            m.succeed("umount /mnt/rootfs")

    with subtest("docker-to-data --go: switched, Docker on the disk, everything back, the old data kept"):
        print(late.succeed(f"docker-to-data --go --allow-stop --system {disk_system} 2>&1"))
        moved(late)
        late.succeed("test ! -e /data/.docker-to-data")
        late.succeed("systemctl cat var-lib-docker.mount")
        late.succeed("test -e /dev/rc-data")
        assert claude_tmpdir(late) == "/data/tmp", claude_tmpdir(late)
        assert "containerd" in old_data(late)
        late.succeed("test -z \"$(systemctl list-units --failed --plain --no-legend)\"")
        assert "already on the disk" in late.succeed("docker-to-data --go 2>&1")

    with subtest("--rollback; moving again needs --discard-disk-changes"):
        print(late.succeed("docker-to-data --rollback 2>&1"))
        late.fail("mountpoint -q /var/lib/docker")
        serves(late, "hello")
        late.fail("docker-to-data --free-old --go 2>&1")
        print(late.fail("docker-to-data --go 2>&1"))
        print(late.succeed("docker-to-data --go --discard-disk-changes 2>&1"))
        moved(late)

    with subtest("--free-old: a dry run, then the old data goes, Docker unaffected"):
        print(late.succeed("docker-to-data --free-old 2>&1"))
        assert "containerd" in old_data(late)
        print(late.succeed("docker-to-data --free-old --go 2>&1"))
        assert old_data(late) == [], old_data(late)
        moved(late)
        late.shutdown()

    with subtest("boot with the moved disk: Docker starts on it, its containers come back"):
        # the disk docker-to-data filled, on a fresh host: everything Docker
        # has is on it
        booted.state_dir.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(late.state_dir / "vol.img", booted.state_dir / "vol.img")
        booted.wait_for_unit("docker.service", timeout=1800)
        wait_mounted(booted, "/data")
        docker_on_disk(booted)
        moved(booted)
        booted.succeed("test -z \"$(systemctl list-units --failed --plain --no-legend)\"")
  '';
}
