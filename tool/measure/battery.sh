#!/usr/bin/env bash
# Measures what the app costs in battery and data while the phone is unplugged: README.md, "Battery and data".
#
#   tool/measure/battery.sh start <label> <exempt|not-exempt|no-foreground>   then unplug the phone
#   tool/measure/battery.sh end <run directory>                               once plugged in again
#
# Writes tool/measure/out/<label>-<time>/: meta.txt, netstats-start.txt, netstats-end.txt, batterystats.txt
# and report.txt. battery.mjs drops the other apps' lines before anything is saved.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
pkg=${PKG:-dev.devfrs.supabase_realtime_push_example}

usage() { echo "usage: battery.sh start <label> <exempt|not-exempt|no-foreground>, or battery.sh end <run directory>" >&2 && exit 2; }

for tool in adb node; do
  command -v "$tool" > /dev/null || { echo "$tool not found" >&2 && exit 1; }
done

phone() { adb shell "$@" | tr -d '\r'; }

app_uid() { phone pm list packages -U --user 0 "$pkg" | awk -v p="package:$pkg" '$1 == p { sub(/^uid:/, "", $2); sub(/,.*/, "", $2); print $2 }'; }

level() { phone dumpsys battery | awk '$1 == "level:" { print $2 }'; }

# --poll first: the history is otherwise up to half an hour old.
netstats() {
  adb shell dumpsys netstats --poll > /dev/null
  phone dumpsys netstats --full --uid | node "$here/battery.mjs" own-netstats "$uid"
}

case ${1:-} in
  start)
    [[ $# == 3 ]] || usage
    label=$2
    mode=$3
    case $mode in
      exempt) exempt=true ;;
      not-exempt | no-foreground) exempt=false ;;
      *) usage ;;
    esac
    # One phone: with more, set ANDROID_SERIAL.
    adb get-state > /dev/null
    uid=$(app_uid)
    [[ $uid =~ ^[0-9]+$ ]] || { echo "$pkg is not installed (another app: set PKG)" >&2 && exit 1; }
    actual=$(phone dumpsys deviceidle whitelist "=$pkg")
    [[ $actual == "$exempt" ]] || { echo "mode $mode needs battery exemption $exempt, the phone says: $actual" >&2 && exit 1; }
    # The app saves foregroundService when notifications are turned on: a new build alone keeps the old mode.
    service=$(phone dumpsys activity services "$pkg/dev.devfrs.supabase_realtime_push.RealtimePushService")
    [[ $mode != exempt || $service == *ServiceRecord* ]] || { echo "the service is not running: open the app and turn notifications on" >&2 && exit 1; }
    foreground=false
    [[ $service != *isForeground=true* ]] || foreground=true
    expected=false
    [[ $mode != not-exempt ]] || expected=true
    [[ $foreground == "$expected" ]] || { echo "mode $mode needs the service's isForeground=$expected, the phone says: $foreground. README.md, \"One run\", says how to change the mode" >&2 && exit 1; }

    level=$(level)
    started=$(phone date +%s)
    [[ $level =~ ^[0-9]+$ && $started =~ ^[0-9]+$ ]] || { echo "the phone did not give its battery level and time" >&2 && exit 1; }

    out="$here/out/$label-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$out"
    {
      echo "label $label"
      echo "mode $mode"
      echo "package $pkg"
      echo "uid $uid"
      echo "phone $(phone getprop ro.product.manufacturer) $(phone getprop ro.product.model)"
      echo "android $(phone getprop ro.build.version.release)"
      echo "date $(date -u +%Y-%m-%d)"
      echo "level $level"
      echo "started $started"
    } > "$out/meta.txt"
    netstats > "$out/netstats-start.txt"
    adb shell dumpsys batterystats --reset > /dev/null
    echo "started: unplug the phone now. When the time is up, plug it in and, before unplugging it again, run"
    echo "  tool/measure/battery.sh end $out"
    ;;
  end)
    [[ $# == 2 && -f $2/meta.txt ]] || usage
    out=$2
    [[ ! -f $out/batterystats.txt ]] || { echo "$out has already ended: node tool/measure/battery.mjs report $out" >&2 && exit 1; }
    adb get-state > /dev/null
    pkg=$(awk '$1 == "package" { print $2 }' "$out/meta.txt")
    uid=$(awk '$1 == "uid" { print $2 }' "$out/meta.txt")
    [[ $(app_uid) == "$uid" ]] || { echo "$pkg no longer has uid $uid: another phone, or the app was reinstalled" >&2 && exit 1; }
    netstats > "$out/netstats-end.txt"
    # -c, not --checkin: that one can answer with an older, saved session, and deletes it.
    phone dumpsys batterystats -c --charged | node "$here/battery.mjs" own-batterystats "$uid" > "$out/batterystats.tmp"
    # Before the run is marked as ended, so a dump that failed can be taken again.
    grep -q ',l,bt,' "$out/batterystats.tmp" || { echo "the batterystats dump is empty: run this again, the phone still plugged in" >&2 && exit 1; }
    # In variables first: set -e does not see a command that fails inside echo's $(…).
    level_end=$(level)
    ended=$(phone date +%s)
    [[ $level_end =~ ^[0-9]+$ && $ended =~ ^[0-9]+$ ]] || { echo "the phone did not answer: run this again, still plugged in" >&2 && exit 1; }
    printf 'level_end %s\nended %s\n' "$level_end" "$ended" >> "$out/meta.txt"
    mv "$out/batterystats.tmp" "$out/batterystats.txt"
    node "$here/battery.mjs" report "$out" | tee "$out/report.txt"
    ;;
  *) usage ;;
esac
