#!/bin/bash
set -euo pipefail

TITLE="Pengingat Sholat"
LOC="Bekasi"
COUNTDOWN=60
SNOOZE_MIN=5

# Grace untuk eksekusi telat karena sistem sibuk/resume (label tetap benar)
GRACE_EXEC_MIN=10
# Toleransi ketertinggalan yang masih boleh diingatkan
MISSED_LIMIT_MIN=30

URGENT_FLAG="$HOME/.cache/urgent.lock.disable"
SCHEDULE_FILE="$HOME/.cache/sholat_schedule.tsv"   # DAY<TAB>Name<TAB>HH:MM
CUTOFF_FILE="$HOME/.cache/sholat_cutoff_isha"      # "YYYY-MM-DD HH:MM"

# ===== DND (KDE) =====
have_qdbus() { command -v qdbus-qt6 >/dev/null 2>&1; }

dnd_state() {
  qdbus-qt6 org.freedesktop.Notifications /org/freedesktop/Notifications \
    org.freedesktop.Notifications.Inhibited 2>/dev/null | tr -d '\r' || true
}

dnd_toggle() {
  qdbus-qt6 org.kde.kglobalaccel /component/plasmashell \
    invokeShortcut "toggle do not disturb" >/dev/null 2>&1 || true
}

dnd_set() {
  local target="$1"
  local cur
  cur="$(dnd_state || true)"
  [[ -z "${cur:-}" ]] && return 0
  [[ "$cur" != "$target" ]] && dnd_toggle
}

# ===== Guards =====
[ -f "$URGENT_FLAG" ] && exit 0

# Mode tidur: setelah Isya lewat, tidak ada reminder lagi
if [ -f "$CUTOFF_FILE" ]; then
  CUTOFF_TS="$(cat "$CUTOFF_FILE" 2>/dev/null || true)"
  if [ -n "${CUTOFF_TS:-}" ]; then
    NOW_EPOCH="$(date +%s)"
    CUTOFF_EPOCH="$(date -d "$CUTOFF_TS" +%s 2>/dev/null || echo 0)"
    if [ "$CUTOFF_EPOCH" -gt 0 ] && [ "$NOW_EPOCH" -ge "$CUTOFF_EPOCH" ]; then
      exit 0
    fi
  fi
fi

# ===== Pilih sholat yang relevan berdasarkan waktu sekarang =====
NOW_EPOCH="$(date +%s)"
GRACE_EXEC_SEC=$((GRACE_EXEC_MIN*60))
MISSED_LIMIT_SEC=$((MISSED_LIMIT_MIN*60))

SHOLAT_NAME=""
SHOLAT_TS=""
SHOLAT_EPOCH=0
SHOLAT_STATUS="upcoming"   # upcoming|missed

# Jika schedule belum ada, jangan ganggu user
[ -f "$SCHEDULE_FILE" ] || exit 0

# Cari event terdekat:
# 1) Kalau ada event dalam +/- GRACE_EXEC => itu dianggap event aktif (sinkron label)
# 2) Kalau tidak, pilih event masa depan terdekat (upcoming)
# 3) Kalau tidak ada masa depan, exit (harusnya tidak terjadi sebelum cutoff Isya)
best_abs=999999999
best_name=""
best_ts=""
best_epoch=0

best_future_epoch=0
best_future_name=""
best_future_ts=""

while IFS=$'\t' read -r day name hm; do
  [ -n "${day:-}" ] || continue
  [ -n "${name:-}" ] || continue
  [ -n "${hm:-}" ] || continue

  ev_epoch="$(date -d "$day $hm" +%s 2>/dev/null || echo 0)"
  [ "$ev_epoch" -gt 0 ] || continue

  diff=$((ev_epoch - NOW_EPOCH))
  abs=${diff#-}

  # 1) Dalam grace window +/- 10 menit
  if [ "$abs" -le "$GRACE_EXEC_SEC" ] && [ "$abs" -lt "$best_abs" ]; then
    best_abs="$abs"
    best_name="$name"
    best_ts="$day $hm"
    best_epoch="$ev_epoch"
  fi

  # 2) Future terdekat
  if [ "$diff" -ge 0 ]; then
    if [ "$best_future_epoch" -eq 0 ] || [ "$ev_epoch" -lt "$best_future_epoch" ]; then
      best_future_epoch="$ev_epoch"
      best_future_name="$name"
      best_future_ts="$day $hm"
    fi
  fi
done < "$SCHEDULE_FILE"

if [ -n "$best_name" ]; then
  SHOLAT_NAME="$best_name"
  SHOLAT_TS="$best_ts"
  SHOLAT_EPOCH="$best_epoch"
else
  if [ -n "$best_future_name" ]; then
    SHOLAT_NAME="$best_future_name"
    SHOLAT_TS="$best_future_ts"
    SHOLAT_EPOCH="$best_future_epoch"
  else
    exit 0
  fi
fi

# Tentukan status missed/upcoming berdasar batas 30 menit
# Jika sudah lewat, tapi masih <=30 menit => boleh ingatkan dengan "terlewat X menit"
# Jika lewat >30 menit => JANGAN tampilkan (anggap sudah dilakukan, fokus next)
delta=$((NOW_EPOCH - SHOLAT_EPOCH))
if [ "$delta" -gt 0 ]; then
  if [ "$delta" -le "$MISSED_LIMIT_SEC" ]; then
    SHOLAT_STATUS="missed"
  else
    # lewat terlalu lama, cari next future (fokus jadwal berikutnya)
    if [ -n "$best_future_name" ] && [ "$best_future_epoch" -gt "$NOW_EPOCH" ]; then
      SHOLAT_NAME="$best_future_name"
      SHOLAT_TS="$best_future_ts"
      SHOLAT_EPOCH="$best_future_epoch"
      SHOLAT_STATUS="upcoming"
    else
      exit 0
    fi
  fi
fi

# Pesan ringkas
if [ "$SHOLAT_STATUS" = "missed" ]; then
  mins=$((delta/60))
  DESC="${SHOLAT_NAME} — ${LOC}\n${SHOLAT_TS}\nTerlewat ${mins} menit"
else
  DESC="${SHOLAT_NAME} — ${LOC}\n${SHOLAT_TS}"
fi

# ===== Focus mode ON selama dialog =====
DND_ORIG=""
if have_qdbus; then
  DND_ORIG="$(dnd_state || true)"
  dnd_set "true"
fi

cleanup() {
  if [ -n "${DND_ORIG:-}" ] && have_qdbus; then
    dnd_set "$DND_ORIG"
  fi
}
trap cleanup EXIT

notify-send -t 15000 "$TITLE" "$DESC"

DIALOG="Saatnya ${SHOLAT_NAME} (${LOC})\n${SHOLAT_TS}"
if [ "$SHOLAT_STATUS" = "missed" ]; then
  DIALOG+="\nTerlewat ${mins} menit (batas toleransi ${MISSED_LIMIT_MIN} menit)"
fi
DIALOG+="\n\nPilih opsi:\n- Cancel\n- Snooze ${SNOOZE_MIN}m\n- Lock"

set +e
timeout "$COUNTDOWN" kdialog --title "$TITLE" --warningyesnocancel "$DIALOG" \
  --yes-label "Lock" \
  --no-label "Snooze ${SNOOZE_MIN}m" \
  --cancel-label "Cancel"
RC=$?
set -e

[ -f "$URGENT_FLAG" ] && exit 0

case "$RC" in
  0)
    loginctl lock-session
    ;;
  1)
    # Snooze hanya jika tidak melewati cutoff Isya
    if [ -f "$CUTOFF_FILE" ]; then
      CUTOFF_TS="$(cat "$CUTOFF_FILE" 2>/dev/null || true)"
      if [ -n "${CUTOFF_TS:-}" ]; then
        CUTOFF_EPOCH="$(date -d "$CUTOFF_TS" +%s 2>/dev/null || echo 0)"
        NEXT_EPOCH=$((NOW_EPOCH + SNOOZE_MIN*60))
        if [ "$CUTOFF_EPOCH" -gt 0 ] && [ "$NEXT_EPOCH" -ge "$CUTOFF_EPOCH" ]; then
          notify-send -t 8000 "$TITLE" "Snooze dibatalkan (mode tidur setelah Isya)."
          exit 0
        fi
      fi
    fi
    notify-send -t 8000 "$TITLE" "Snooze ${SNOOZE_MIN} menit."
    systemd-run --user --quiet --on-active="${SNOOZE_MIN}m" --unit=reminder-lock-snooze reminder-lock.service
    ;;
  2)
    notify-send -t 8000 "$TITLE" "Dibatalkan sekali ini."
    ;;
  124)
    loginctl lock-session
    ;;
  *)
    notify-send -t 8000 "$TITLE" "Dialog error (RC=$RC)."
    ;;
esac
