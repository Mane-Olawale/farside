#!/bin/sh
# Shapes this Mac's traffic to one of the plan's network profiles (plan section 17) with dummynet,
# for manual runs: start a session from the iPad, apply a profile, do the scripted session
# (scroll a long page, play a video window, type, idle), read the iPad's stats overlay.
#
#   sudo Tools/NetProfiles/netprofile.sh good-home     # or average, mobile, poor, very-poor, lan
#   sudo Tools/NetProfiles/netprofile.sh off
#
# Shapes UDP to and from the iPad only, so the rest of the Mac is untouched: set IPAD to its
# address (Settings > Wi-Fi > the network > IP Address). Affects only this Mac's side, so the
# delay given is one-way, applied in each direction.
set -eu

profile="${1:-}"
ipad="${IPAD:-}"
# Under com.apple/, which the stock pf.conf already loads for dummynet rules.
anchor="com.apple/farside-netprofile"

off() {
  pfctl -a "$anchor" -F all 2>/dev/null || true
  dnctl -q flush 2>/dev/null || true
  echo "shaping off"
}

case "$profile" in
  off) off; exit 0 ;;
  lan)        delay=1;   loss=0;     bw="" ;;
  good-home)  delay=15;  loss=0.001; bw=50Mbit/s ;;
  average)    delay=30;  loss=0.005; bw=15Mbit/s ;;
  mobile)     delay=50;  loss=0.01;  bw=6Mbit/s ;;
  poor)       delay=100; loss=0.03;  bw=2Mbit/s ;;
  very-poor)  delay=200; loss=0.05;  bw=1Mbit/s ;;
  *) echo "usage: sudo IPAD=<address> $0 lan|good-home|average|mobile|poor|very-poor|off" >&2; exit 2 ;;
esac

[ -n "$ipad" ] || { echo "Set IPAD to the iPad's address." >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "Run with sudo: dummynet needs root." >&2; exit 2; }

off >/dev/null
if [ -n "$bw" ]; then
  dnctl pipe 1 config bw "$bw" delay "$delay" plr "$loss"
  dnctl pipe 2 config bw "$bw" delay "$delay" plr "$loss"
else
  dnctl pipe 1 config delay "$delay" plr "$loss"
  dnctl pipe 2 config delay "$delay" plr "$loss"
fi
printf 'dummynet out proto udp to %s pipe 1\ndummynet in proto udp from %s pipe 2\n' "$ipad" "$ipad" | pfctl -a "$anchor" -f -
pfctl -E >/dev/null 2>&1 || true
echo "shaping UDP with $ipad: $profile ($delay ms each way, loss $loss${bw:+, $bw})"
