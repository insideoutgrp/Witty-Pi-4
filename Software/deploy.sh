#!/bin/bash
# file: deploy.sh
#
# One-liner deployment script for Witty Pi 4 DST fix (v4.24).
# Run on a Pi with:
#   curl -sSL https://raw.githubusercontent.com/insideoutgrp/Witty-Pi-4/main/Software/deploy.sh | sudo bash
#

set -e

if [ "$(id -u)" != 0 ]; then
  echo 'Sorry, you need to run this script with sudo'
  exit 1
fi

REPO_URL="https://github.com/insideoutgrp/Witty-Pi-4"
BRANCH="main"
TMP_DIR=$(mktemp -d)

# Sync $src_dir/*.wpi into $dst_dir/, exactly:
#   - removes .wpi files on device not present in source
#   - adds source files not on device
#   - updates files whose content differs
#   - preserves schedule.wpi (the user's active selection)
sync_schedules() {
  local src_dir="$1"
  local dst_dir="$2"
  if [ ! -d "$src_dir" ]; then
    echo '  No source schedules directory found, skipping.'
    return 0
  fi
  mkdir -p "$dst_dir"
  local added=0 updated=0 removed=0 unchanged=0
  # Phase 1: remove device schedules not in source (skip active schedule.wpi)
  if [ -d "$dst_dir" ]; then
    for existing in "$dst_dir"/*.wpi; do
      [ -e "$existing" ] || continue
      local name=$(basename "$existing")
      [ "$name" = "schedule.wpi" ] && continue
      if [ ! -f "$src_dir/$name" ]; then
        rm -f "$existing"
        echo "  Removed: $name"
        removed=$((removed + 1))
      fi
    done
  fi
  # Phase 2: add or update from source
  for src in "$src_dir"/*.wpi; do
    [ -e "$src" ] || continue
    local name=$(basename "$src")
    if [ -f "$dst_dir/$name" ]; then
      if ! cmp -s "$src" "$dst_dir/$name"; then
        cp "$src" "$dst_dir/$name"
        echo "  Updated: $name"
        updated=$((updated + 1))
      else
        unchanged=$((unchanged + 1))
      fi
    else
      cp "$src" "$dst_dir/$name"
      echo "  Added:   $name"
      added=$((added + 1))
    fi
  done
  echo "  Total: $added added, $updated updated, $removed removed, $unchanged unchanged."
}

echo '================================================================================'
echo '|                                                                              |'
echo '|          Witty Pi 4 DST Fix (v4.24) - Remote Deploy                          |'
echo '|                                                                              |'
echo '================================================================================'
echo ''

# detect existing installation. NEVER resolve to /root: root-cron runs
# (autoUpdate.sh, v4.53+) have no SUDO_USER and $HOME=/root — the v5 line
# shipped shadow /root installs exactly this way until its v5.49 fix. The
# fleet standard is the pi home, so prefer it outright.
WITTYPI_DIR=""
for cand in "/home/pi/wittypi" \
            "$([ -n "$SUDO_USER" ] && eval echo "~$SUDO_USER" || echo /nonexistent)/wittypi" \
            "$HOME/wittypi"; do
  case "$cand" in /root/*) continue ;; esac
  [ -d "$cand" ] && { WITTYPI_DIR="$cand"; break; }
done
# retire any stray shadow install a root-context run may have left
if [ -n "$WITTYPI_DIR" ] && [ -d /root/wittypi ]; then
  echo '>>> Retiring stray shadow install at /root/wittypi (root-cron artefact)'
  rm -rf /root/wittypi
fi

# download the repo — API mirror first (site NAT IPs get 429-banned by
# GitHub under fleet probing; the droplet caches one copy for everyone),
# GitHub direct as fallback. gzip -t so an HTML error page saved as
# .tar.gz cleanly triggers the fallback instead of a confusing tar error.
fetch_tarball() {
  wget -q "$1" -O "$TMP_DIR/wittypi.tar.gz" && gzip -t "$TMP_DIR/wittypi.tar.gz" 2>/dev/null
}
echo ">>> Downloading Witty-Pi-4 ($BRANCH)"
{ [ "$BRANCH" = "main" ] && fetch_tarball "https://api.insideoutgroup.co.uk/v1/sw/legacy/main.tar.gz"; } \
  || fetch_tarball "$REPO_URL/archive/refs/heads/$BRANCH.tar.gz" || {
  echo 'Error: Failed to download from mirror or GitHub. Check your internet connection.'
  rm -rf "$TMP_DIR"
  exit 1
}
tar -xzf "$TMP_DIR/wittypi.tar.gz" -C "$TMP_DIR"
SRC_DIR="$TMP_DIR/Witty-Pi-4-$BRANCH/Software"
echo '  Done.'
echo ''

if [ ! -z "$WITTYPI_DIR" ] && [ -f "$WITTYPI_DIR/utilities.sh" ]; then
  # --- UPDATE existing installation ---
  CURRENT_VER=$(grep "SOFTWARE_VERSION=" "$WITTYPI_DIR/utilities.sh" | head -1 | grep -o "'[^']*'" | tr -d "'")
  TARGET_VER=$(grep "SOFTWARE_VERSION=" "$SRC_DIR/wittypi/utilities.sh" | head -1 | grep -o "'[^']*'" | tr -d "'")
  echo ">>> Existing installation found at $WITTYPI_DIR (v${CURRENT_VER:-unknown})"

  if [ "$CURRENT_VER" = "$TARGET_VER" ]; then
    echo "  Already at v${TARGET_VER}, no update needed."
    rm -rf "$TMP_DIR"
    exit 0
  fi

  echo "  Updating to v${TARGET_VER}..."
  # v4.45: utilities.sh is copied LAST because it carries SOFTWARE_VERSION,
  # which the already-at-target check above reads. If the deploy is
  # interrupted mid-loop (these devices power off on schedule), a
  # version-first order left new utilities + old scripts and every rerun
  # said "already up to date" - locking the mixed install in permanently.
  # With version-last, an interrupted deploy simply reruns.
  UPDATE_FILES="daemon.sh runScript.sh wittyPi.sh syncTime.sh checkInternet.sh buttonRelay.sh camera.sh autoUpdate.sh utilities.sh"

  # backup
  BACKUP_DIR="$WITTYPI_DIR/backup_v${CURRENT_VER:-old}_$(date +%Y%m%d_%H%M%S)"
  echo "  Backup: $BACKUP_DIR"
  mkdir -p "$BACKUP_DIR"
  for f in $UPDATE_FILES; do
    [ -f "$WITTYPI_DIR/$f" ] && cp "$WITTYPI_DIR/$f" "$BACKUP_DIR/$f"
  done

  # copy updated scripts atomically: write to a .new file then mv into
  # place. If a reboot or kill interrupts the copy, the daemon will still
  # find the previous (valid) version on disk instead of a half-written
  # file that fails syntax checks at the next source.
  for f in $UPDATE_FILES; do
    if [ -f "$SRC_DIR/wittypi/$f" ]; then
      cp "$SRC_DIR/wittypi/$f" "$WITTYPI_DIR/$f.new"
      chmod +x "$WITTYPI_DIR/$f.new"
      # syntax check before swapping in - protects against bad pushes
      if bash -n "$WITTYPI_DIR/$f.new" 2>/dev/null; then
        mv "$WITTYPI_DIR/$f.new" "$WITTYPI_DIR/$f"
        echo "  Updated $f"
      else
        rm -f "$WITTYPI_DIR/$f.new"
        echo "  SKIPPED $f (syntax check failed - keeping previous version)"
        ((ERR++)) 2>/dev/null || true
      fi
    fi
  done

  # sync schedules: make the device's schedules/ folder match the repo's
  # Schedules/ exactly. Removes obsolete .wpi files, adds new ones, updates
  # changed ones. The active selection (schedule.wpi) is preserved as user
  # state and never auto-deleted.
  if [ -d "$SRC_DIR/../Schedules" ]; then
    echo ''
    echo '>>> Syncing schedules'
    sync_schedules "$SRC_DIR/../Schedules" "$WITTYPI_DIR/schedules"
  fi

  # also update install.sh in parent dir
  INSTALL_DIR="$(dirname "$WITTYPI_DIR")"
  if [ -f "$SRC_DIR/install.sh" ]; then
    cp "$SRC_DIR/install.sh" "$INSTALL_DIR/install.sh" 2>/dev/null || true
  fi

  # fix ownership
  if [ ! -z "$SUDO_USER" ]; then
    chown -R $SUDO_USER:$(id -g -n $SUDO_USER) "$WITTYPI_DIR" 2>/dev/null
  fi

  # restart daemon: kill the daemon and ANY backgrounded child (runScript.sh)
  # that may still be writing to I2C alarm registers. Two concurrent writers
  # could otherwise leave registers in an inconsistent state.
  echo ''
  echo '>>> Restarting daemon'
  if [ -f /var/run/wittypi_daemon.pid ]; then
    OLD_PID=$(cat /var/run/wittypi_daemon.pid 2>/dev/null)
    if [ ! -z "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
      kill "$OLD_PID" 2>/dev/null
      sleep 1
      echo '  Stopped old daemon.'
    fi
  fi
  # also kill any orphaned runScript.sh from the previous daemon's background launch
  pkill -f "$WITTYPI_DIR/runScript.sh" 2>/dev/null && echo '  Stopped any active runScript.sh.'
  # v4.51: also stop the button->relay watcher; the restarted daemon spawns
  # a fresh one. Without this, watchers accumulated across deploys and each
  # toggled the relay per press (two instances = no net pin change).
  pkill -f "$WITTYPI_DIR/buttonRelay.sh" 2>/dev/null && echo '  Stopped old buttonRelay watcher.'
  sleep 1
  "$WITTYPI_DIR/daemon.sh" &
  sleep 1
  DAEMON_PID=$(ps --ppid $! -o pid= 2>/dev/null)
  if [ ! -z "$DAEMON_PID" ]; then
    echo "$DAEMON_PID" > /var/run/wittypi_daemon.pid
    echo "  Daemon restarted (PID: $DAEMON_PID)."
  else
    echo '  Daemon will start on next reboot.'
  fi

  # immediate time sync to migrate RTC to UTC
  # v4.45: capture status instead of letting a non-zero exit kill the
  # deploy under `set -e`. syncTime.sh legitimately exits non-zero when
  # the just-restarted daemon holds the I2C lock or the MCU probe races
  # it; that abort previously ran BEFORE the cron entries below were
  # installed, leaving fresh conversions with no time-sync and no
  # connectivity watchdog at all.
  echo ''
  echo '>>> Syncing time and migrating RTC to UTC'
  SYNC_RC=0
  "$WITTYPI_DIR/syncTime.sh" >> "$WITTYPI_DIR/wittyPi.log" 2>&1 || SYNC_RC=$?
  if [ $SYNC_RC -eq 0 ]; then
    echo '  RTC migrated to UTC.'
  else
    echo '  No internet - RTC will be migrated on next sync.'
  fi

  # set up cron job for periodic time sync
  echo ''
  echo '>>> Setting up periodic time sync'
  CRON_CMD="$WITTYPI_DIR/syncTime.sh >> $WITTYPI_DIR/wittyPi.log 2>&1"
  # remove any existing syncTime cron entry then add the current one
  (crontab -l 2>/dev/null | grep -vF 'syncTime.sh'; echo "*/15 * * * * $CRON_CMD") | crontab -
  echo '  Cron job set: sync time every 15 minutes.'

  # set up cron job for internet connectivity check (offset from syncTime)
  echo ''
  echo '>>> Setting up internet connectivity check'
  NET_CHECK_CMD="$WITTYPI_DIR/checkInternet.sh >> $WITTYPI_DIR/wittyPi.log 2>&1"
  (crontab -l 2>/dev/null | grep -vF 'checkInternet.sh'; echo "7,22,37,52 * * * * $NET_CHECK_CMD") | crontab -
  echo '  Cron job set: check internet every 15 min (at :07/:22/:37/:52).'
  # ensure the script is present and executable on device
  chmod +x "$WITTYPI_DIR/checkInternet.sh" 2>/dev/null

  # ---- IOVision fleet additions (v4.53) — ported from the vision-service
  # (v5) line so legacy-firmware devices join fleet management: daily
  # camera settings snapshot, daily self-update (opt-in from the
  # dashboard; see autoUpdate.sh), and the connector.
  if ! command -v gphoto2 >/dev/null 2>&1; then
    echo ''
    echo '>>> Installing gphoto2 (camera.sh dependency)'
    apt-get install -y -qq gphoto2 \
      || echo '  WARN: gphoto2 install failed - camera.sh needs it; rerun deploy or install manually.'
  fi
  chmod +x "$WITTYPI_DIR/camera.sh" "$WITTYPI_DIR/autoUpdate.sh" 2>/dev/null || true
  CAM_LOG_CMD="$WITTYPI_DIR/camera.sh logsettings >> $WITTYPI_DIR/wittyPi.log 2>&1"
  AUTO_UPD_CMD="$WITTYPI_DIR/autoUpdate.sh >> $WITTYPI_DIR/wittyPi.log 2>&1"
  (crontab -l 2>/dev/null | grep -vF 'logsettings' | grep -vF 'autoUpdate.sh'; \
   echo "5,20,35,50 * * * * $CAM_LOG_CMD"; \
   echo "12,27,42,57 * * * * $AUTO_UPD_CMD") | crontab -
  echo '  Cron set: daily camera settings snapshot (attempts at :05/:20/:35/:50);'
  echo '            daily auto-update check (attempts at :12/:27/:42/:57).'

  # Connector code lands on EVERY device; it only RUNS where
  # /etc/iovision/config.yaml exists (written at enrolment). Atomic .new +
  # syntax gate, python files gated with py_compile — same rules as v5.
  if [ -d "$SRC_DIR/connector" ]; then
    echo ''
    echo '>>> Updating connector (iovision fleet module)'
    mkdir -p "$WITTYPI_DIR/connector"
    for f in agent.py collect.sh victron.py vision-connector.service README.md; do
      if [ -f "$SRC_DIR/connector/$f" ]; then
        cp "$SRC_DIR/connector/$f" "$WITTYPI_DIR/connector/$f.new"
        CONN_OK=1
        case "$f" in
          *.py) python3 -m py_compile "$WITTYPI_DIR/connector/$f.new" 2>/dev/null || CONN_OK=0 ;;
          *.sh) bash -n "$WITTYPI_DIR/connector/$f.new" 2>/dev/null || CONN_OK=0 ;;
        esac
        if [ $CONN_OK -eq 1 ]; then
          mv "$WITTYPI_DIR/connector/$f.new" "$WITTYPI_DIR/connector/$f"
          echo "  Updated connector/$f"
        else
          rm -f "$WITTYPI_DIR/connector/$f.new"
          echo "  SKIPPED connector/$f (syntax check failed - keeping previous version)"
        fi
      fi
    done
    chown -R pi:pi "$WITTYPI_DIR/connector" 2>/dev/null || true
    if [ -f /etc/iovision/config.yaml ]; then
      python3 -c 'import requests, yaml' 2>/dev/null \
        || apt-get install -y -qq python3-requests python3-yaml \
        || echo '  WARN: connector deps install failed - rerun deploy or install manually.'
      # v4.67: victron.py talks to BlueZ over D-Bus (both usually preinstalled
      # on Raspberry Pi OS; without them the reader reports vic_fail and the
      # rest of the connector is unaffected).
      python3 -c 'import dbus, gi' 2>/dev/null \
        || apt-get install -y -qq python3-dbus python3-gi \
        || echo '  WARN: python3-dbus/python3-gi install failed - Victron reads disabled until installed.'
      cp "$WITTYPI_DIR/connector/vision-connector.service" /etc/systemd/system/vision-connector.service 2>/dev/null || true
      systemctl daemon-reload 2>/dev/null || true
      systemctl enable vision-connector.service 2>/dev/null || true
      systemctl restart vision-connector.service 2>/dev/null \
        && echo '  Connector restarted (enrolled device).' \
        || echo '  WARN: connector failed to start - check: systemctl status vision-connector'
    fi
  fi

  # Strip any gpio-shutdown dtoverlay configured for GPIO-4 from the boot
  # config. The Witty Pi button is hardwired to both PIN_BUTTON on the
  # ATtiny AND GPIO-4 on the Pi header. If a prior UUGear install (or
  # someone configuring gpio-shutdown manually) left this overlay in
  # place, pressing the button drives GPIO-4 low which makes systemd
  # immediately shutdown the Pi - regardless of firmware Rev 14's
  # button-disable behaviour. Strip it so the button cannot trigger
  # shutdown via the kernel either.
  echo ''
  echo '>>> Checking /boot/config.txt for gpio-shutdown overlay'
  CFG=''
  if [ -f /boot/firmware/config.txt ]; then
    CFG=/boot/firmware/config.txt
  elif [ -f /boot/config.txt ]; then
    CFG=/boot/config.txt
  fi
  if [ -n "$CFG" ]; then
    if grep -Eq '^\s*dtoverlay=gpio-shutdown' "$CFG"; then
      cp "$CFG" "${CFG}.bak"
      sed -i.tmp '/^\s*dtoverlay=gpio-shutdown/d' "$CFG"
      rm -f "${CFG}.tmp"
      echo "  Removed gpio-shutdown overlay from $CFG (backup: ${CFG}.bak)."
      echo '  Effective on next reboot.'
    else
      echo '  No gpio-shutdown overlay found.'
    fi
  else
    echo '  No /boot/config.txt found, skipping.'
  fi

  # NOTE: BCM2835 hardware watchdog enablement was REMOVED in v4.38/v5.21
  # after a field-device reboot loop. The schedule/alarm pipeline already
  # has multiple independent failsafes (firmware Guaranteed Wake,
  # runScript fallback alarms, daemon retry, cron-based time/internet
  # checks). If a previous deploy enabled the watchdog, strip the setting
  # as a precaution so it can't compound any boot-time issues.
  if [ -f /etc/systemd/system.conf ]; then
    if grep -qE '^\s*RuntimeWatchdogSec=' /etc/systemd/system.conf; then
      sed -i.bak '/^\s*RuntimeWatchdogSec=/d' /etc/systemd/system.conf
      systemctl daemon-reexec 2>/dev/null || true
      echo '  Disabled previously-configured RuntimeWatchdogSec (precaution).'
    fi
  fi

  echo ''
  echo '================================================================================'
  echo "  Update complete! v${CURRENT_VER} -> v${TARGET_VER}"
  echo ''
  echo '  RTC will be migrated to UTC automatically.'
  echo '  If offline, run wittyPi.sh and choose option 1 after verifying system time.'
  echo ''
  echo "  Rollback: sudo cp $BACKUP_DIR/* $WITTYPI_DIR/ && sudo reboot"
  echo '================================================================================'

else
  # --- FRESH installation ---
  echo '>>> No existing installation found. Running full install...'
  # install.sh installs into ./wittypi relative to its working directory, so
  # it must run from the target user's home -- NOT from inside the source
  # checkout (which ships its own wittypi/ folder and would be mistaken for
  # an existing install). WITTYPI_SRC points install.sh at the real source.
  TARGET_USER="${SUDO_USER:-$(id -un)}"
  TARGET_HOME="$(eval echo "~${TARGET_USER}")"
  if [ -z "$TARGET_HOME" ] || [ ! -d "$TARGET_HOME" ]; then
    TARGET_HOME='/home/pi'
  fi
  echo ">>> Installing Witty Pi software into $TARGET_HOME/wittypi"
  ( cd "$TARGET_HOME" && WITTYPI_SRC="$SRC_DIR/wittypi" bash "$SRC_DIR/install.sh" )
fi

# cleanup
rm -rf "$TMP_DIR"
