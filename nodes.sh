#!/bin/bash
# nodes.sh shows the nodes of your subscription and lets you pick which one is the exit.
#   ./nodes.sh            lists the nodes and asks for a number (Return keeps the current one)
#   ./nodes.sh --list     only lists them
#   ./nodes.sh --dry-run  prints the commands, changes nothing
# The change takes effect at once for devices that use the exit node. It needs no password
# beyond the one sudo asks for (the VM belongs to the service account).

source "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

LIST=0
while (( $# )); do
  case $1 in
    --dry-run) DRY=1 ;;
    --list) LIST=1 ;;
    -h | --help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
  shift
done

title "The exit node"
if (( DRY )); then
  say "Would list the nodes with:  limactl shell $VM sudo gw-ctl nodes"
  say "Would pick one with:        limactl shell $VM sudo gw-ctl select <number>"
  exit 0
fi
if ! vm_running; then die "The gateway VM ($VM) is not running. Run ./setup.sh first."; fi
if ! out=$(gw gw-ctl nodes); then
  die "mihomo has no node loaded. Your subscription has not arrived yet (wait a minute), or the link is wrong (./setup.sh --ask)."
fi
say "Nodes of your subscription (* is the exit in use):"
while read -r n mark name; do printf '  %2s %s %s\n' "$n" "$mark" "$name"; done <<< "$out"
(( LIST )) && exit 0
ask r "Number of the node to use (Return keeps the current one):"
[[ -z $r ]] && { say "Kept."; exit 0; }
[[ $r =~ ^[0-9]+$ ]] || die "Type a number from the list."
name=$(gw gw-ctl select "$r" | tail -1) || die "mihomo did not switch. Try another number."
ok "The exit node is now: $name"
say "Phones and laptops on the exit node use it from their next connection."
