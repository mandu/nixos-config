# The runbook that moves a dev host's Docker data onto its data disk; see
# docker-to-data.sh. On a host: sudo nix run github:mandu/nixos-config#docker-to-data
{ writeShellApplication, coreutils, docker, findutils, gawk, gnugrep, gnused, procps, rsync, systemd, util-linux }:

writeShellApplication {
  name = "docker-to-data";
  runtimeInputs = [ coreutils docker findutils gawk gnugrep gnused procps rsync systemd util-linux ];
  text = builtins.readFile ./docker-to-data.sh;
}
