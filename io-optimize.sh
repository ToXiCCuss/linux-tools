#!/usr/bin/env bash
#
# io-optimize.sh
# ---------------------------------------------------------------------------
# I/O-Latenz-Optimierung für Linux-Server (Datenbank-/Disk-Workloads)
#
# Schritte (alle idempotent, jeweils mit Diagnose vorab):
#   1) NVMe-Energiesparmodi abschalten (GRUB-Parameter)      -> nur Bare-Metal + NVMe
#   2) I/O-Scheduler 'none' für NVMe (udev-Regel)             -> nur falls nicht schon aktiv
#   3) fstab: Mount-Optionen von / ERGÄNZEN (noatime)         -> bestehende Optionen bleiben
#   4) OPTIONAL und nur explizit: barrier=0 (ext4)            -> --unsafe-nobarrier
#
# WICHTIG: barrier=0 / nobarrier macht fsync zur Lüge. Bei Stromausfall,
# Kernel-Panic oder Hard-Reset drohen Dateisystem- und DB-Korruption, wenn
# das Laufwerk einen flüchtigen Schreibcache OHNE Power Loss Protection (PLP)
# hat (typisch: Consumer-NVMe/SSD). Eine USV ersetzt PLP NICHT (Netzteil-
# Defekt, Panic, Reset). Daher ist es standardmäßig AUS.
#
# Nutzung:
#   sudo ./io-optimize.sh                         # sichere Optimierungen, interaktiv
#   sudo ./io-optimize.sh --dry-run               # nur anzeigen (Prompts gelten als "ja")
#   sudo ./io-optimize.sh --unsafe-nobarrier      # zusätzlich barrier=0 anbieten (ext4)
#   sudo ./io-optimize.sh --yes                   # Rückfragen mit "ja" beantworten
#                                                 # (barrier=0 weiterhin nur mit --unsafe-nobarrier)
# ---------------------------------------------------------------------------

set -euo pipefail

DRY_RUN=false
UNSAFE_NOBARRIER=false
ASSUME_YES=false

for arg in "$@"; do
    case "$arg" in
        --dry-run)          DRY_RUN=true ;;
        --unsafe-nobarrier) UNSAFE_NOBARRIER=true ;;
        --yes|-y)           ASSUME_YES=true ;;
        -h|--help)          sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unbekannte Option: $arg (siehe --help)" >&2; exit 2 ;;
    esac
done

# --- Hilfsfunktionen ---------------------------------------------------------

log()  { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
err()  { echo -e "\033[1;31m[FEHLER]\033[0m $*" >&2; }
ok()   { echo -e "\033[1;32m[OK]\033[0m    $*"; }

# Führt einen Befehl direkt aus (ohne eval) oder zeigt ihn im Dry-Run nur an.
run() {
    if $DRY_RUN; then
        echo "  (dry-run) $*"
    else
        "$@"
    fi
}

confirm() {
    local prompt="$1" answer
    if $DRY_RUN || $ASSUME_YES; then
        echo "$prompt [y/N]: ja (automatisch)"
        return 0
    fi
    read -r -p "$prompt [y/N]: " answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]]
}

backup() {
    local f="$1" b
    b="${f}.bak.$(date +%Y%m%d%H%M%S)"
    run cp -a "$f" "$b"
    log "Backup: $b"
}

if [[ $EUID -ne 0 ]] && ! $DRY_RUN; then
    err "Bitte als root ausführen (sudo $0)."
    exit 1
fi

for tool in findmnt lsblk awk; do
    command -v "$tool" >/dev/null 2>&1 || { err "Benötigtes Programm fehlt: $tool"; exit 1; }
done

REBOOT_REQUIRED=false
CHANGES=()

echo "==================================================================="
echo " I/O-Optimierung – Diagnose & Anwendung$($DRY_RUN && echo ' (DRY-RUN)')"
echo "==================================================================="
echo

# --- 1) Diagnose: Virtualisierung --------------------------------------------

SKIP_NVME_TUNING=false
VIRT_TYPE="none"
if command -v systemd-detect-virt >/dev/null 2>&1; then
    VIRT_TYPE=$(systemd-detect-virt || true)
    [[ -z "$VIRT_TYPE" ]] && VIRT_TYPE="none"
fi

if [[ "$VIRT_TYPE" != "none" ]]; then
    warn "Virtualisierung erkannt: '$VIRT_TYPE'."
    warn "NVMe-Power-State- und Scheduler-Tuning wirken hier meist nicht, da der"
    warn "Flaschenhals im Storage-Backend liegt (hohe fsync-Latenz >10 ms deutet darauf hin)."
    if ! confirm "Trotzdem NVMe-/Scheduler-Optimierungen versuchen?"; then
        SKIP_NVME_TUNING=true
        log "NVMe-/Scheduler-Schritte werden übersprungen."
    fi
else
    ok "Keine Virtualisierung erkannt – Bare-Metal."
fi
echo

# --- 2) Diagnose: Root-Dateisystem und Blockgeräte ---------------------------

ROOT_SRC=$(findmnt -n -o SOURCE / | sed 's/\[.*\]//' || true)
ROOT_FSTYPE=$(findmnt -n -o FSTYPE / || true)
log "Root: $ROOT_SRC (Dateisystem: $ROOT_FSTYPE)"

# Alle physischen Platten unter dem Root-Gerät (funktioniert auch mit LVM/dm-crypt/RAID)
mapfile -t ROOT_DISKS < <(lsblk -nrso NAME,TYPE "$ROOT_SRC" 2>/dev/null | awk '$2=="disk"{print $1}' | sort -u)
if [[ ${#ROOT_DISKS[@]} -eq 0 ]]; then
    warn "Zugrundeliegende Platte(n) nicht ermittelbar – NVMe-Schritte werden übersprungen."
else
    log "Zugrundeliegende Platte(n): ${ROOT_DISKS[*]}"
fi

NVME_DISKS=()
for d in "${ROOT_DISKS[@]}"; do
    [[ "$d" == nvme* ]] && NVME_DISKS+=("$d")
done
if [[ ${#NVME_DISKS[@]} -gt 0 ]]; then
    ok "NVMe erkannt: ${NVME_DISKS[*]}"
else
    log "Kein NVMe unter /."
fi

# Schreibcache-Status: 'write through' = kein flüchtiger Cache, Barrieren sind dann ohnehin egal
VOLATILE_CACHE=unknown
for d in "${ROOT_DISKS[@]}"; do
    wc="/sys/block/$d/queue/write_cache"
    if [[ -r "$wc" ]]; then
        val=$(<"$wc")
        log "  $d: write_cache = $val"
        [[ "$val" == "write back" ]] && VOLATILE_CACHE=yes
        [[ "$val" == "write through" && "$VOLATILE_CACHE" != yes ]] && VOLATILE_CACHE=no
    fi
done
echo

DO_NVME=false
if ! $SKIP_NVME_TUNING && [[ ${#NVME_DISKS[@]} -gt 0 ]]; then
    DO_NVME=true
fi

# --- 3) NVMe-Energiesparmodi (GRUB) ------------------------------------------

PARAM="nvme_core.default_ps_max_latency_us=0"
GRUB_FILE="/etc/default/grub"

if $DO_NVME; then
    log "Schritt 1/4: NVMe-Power-Saving per Kernel-Parameter deaktivieren..."
    if grep -qw -- "$PARAM" /proc/cmdline; then
        ok "Parameter ist bereits aktiv (/proc/cmdline)."
    elif command -v grubby >/dev/null 2>&1; then
        run grubby --update-kernel=ALL --args="$PARAM"
        CHANGES+=("Kernel-Parameter via grubby")
        REBOOT_REQUIRED=true
    elif [[ -f "$GRUB_FILE" ]]; then
        if grep -Eq "^[[:space:]]*GRUB_CMDLINE_LINUX(_DEFAULT)?=.*${PARAM}" "$GRUB_FILE"; then
            ok "Parameter steht bereits in $GRUB_FILE (Reboot ausstehend?)."
            REBOOT_REQUIRED=true
        elif grep -Eq '^GRUB_CMDLINE_LINUX_DEFAULT="' "$GRUB_FILE"; then
            backup "$GRUB_FILE"
            run sed -i -E "s/^(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*)\"/\\1 ${PARAM}\"/" "$GRUB_FILE"
            if command -v update-grub >/dev/null 2>&1; then
                run update-grub
            elif command -v grub2-mkconfig >/dev/null 2>&1; then
                if [[ -d /sys/firmware/efi ]]; then
                    warn "UEFI: bitte 'grub2-mkconfig -o <EFI-Pfad>/grub.cfg' manuell ausführen."
                else
                    run grub2-mkconfig -o /boot/grub2/grub.cfg
                fi
            else
                warn "Kein update-grub/grub2-mkconfig gefunden – GRUB-Konfiguration manuell neu erzeugen."
            fi
            CHANGES+=("Kernel-Parameter in $GRUB_FILE")
            REBOOT_REQUIRED=true
        else
            warn "GRUB_CMDLINE_LINUX_DEFAULT=\"...\" in $GRUB_FILE nicht gefunden – bitte '$PARAM' manuell ergänzen."
        fi
    else
        warn "Kein GRUB/grubby gefunden (evtl. systemd-boot) – '$PARAM' manuell zur Kernel-Zeile hinzufügen."
    fi
else
    log "Schritt 1/4 übersprungen (kein NVMe oder Virtualisierung)."
fi
echo

# --- 4) I/O-Scheduler 'none' --------------------------------------------------

if $DO_NVME; then
    log "Schritt 2/4: I/O-Scheduler prüfen..."
    NEED_SCHED=false
    for d in "${NVME_DISKS[@]}"; do
        sp="/sys/block/$d/queue/scheduler"
        [[ -r "$sp" ]] || continue
        cur=$(<"$sp")
        if [[ "$cur" == *"[none]"* ]]; then
            ok "$d nutzt bereits 'none' ($cur)."
        else
            log "$d: $cur -> none"
            NEED_SCHED=true
            if [[ -w "$sp" ]] || $DRY_RUN; then
                $DRY_RUN && echo "  (dry-run) echo none > $sp" || echo none > "$sp"
            fi
        fi
    done

    if $NEED_SCHED; then
        UDEV_RULE="/etc/udev/rules.d/60-nvme-scheduler.rules"
        RULE='ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ENV{DEVTYPE}=="disk", ATTR{queue/scheduler}="none"'
        if [[ -f "$UDEV_RULE" ]] && grep -qxF "$RULE" "$UDEV_RULE"; then
            ok "udev-Regel bereits vorhanden."
        elif $DRY_RUN; then
            echo "  (dry-run) schreibe $UDEV_RULE: $RULE"
        else
            printf '%s\n' "$RULE" > "$UDEV_RULE"
            ok "udev-Regel angelegt: $UDEV_RULE"
            udevadm control --reload-rules || true
        fi
        CHANGES+=("I/O-Scheduler none")
    fi
else
    log "Schritt 2/4 übersprungen."
fi
echo

# --- 5) fstab: Optionen von / ergänzen ----------------------------------------

log "Schritt 3/4: Mount-Optionen für / in /etc/fstab ergänzen..."
FSTAB="/etc/fstab"
ADD_OPTS="noatime"

case "$ROOT_FSTYPE" in
    ext4|xfs|btrfs) ;;
    *) ADD_OPTS="" ; warn "Dateisystem '$ROOT_FSTYPE' – keine automatischen Mount-Optionen." ;;
esac

if $UNSAFE_NOBARRIER; then
    echo
    warn "--unsafe-nobarrier gesetzt."
    if [[ "$ROOT_FSTYPE" != "ext4" ]]; then
        warn "barrier=0 wird nur für ext4 unterstützt ('$ROOT_FSTYPE' lehnt die Option ab, Mount würde scheitern) – übersprungen."
    elif [[ "$VOLATILE_CACHE" == "no" ]]; then
        ok "Laufwerk meldet 'write through' (kein flüchtiger Cache) – barrier=0 bringt nichts, übersprungen."
    else
        warn "Schreibcache-Status: $VOLATILE_CACHE. Ohne PLP drohen bei Stromausfall/Panic Datenverluste."
        if confirm "barrier=0 wirklich setzen (Laufwerk HAT Power Loss Protection)?"; then
            ADD_OPTS="${ADD_OPTS:+$ADD_OPTS,}barrier=0"
        else
            log "barrier=0 wird nicht gesetzt."
        fi
    fi
    echo
fi

if [[ -n "$ADD_OPTS" && -f "$FSTAB" ]]; then
    NEW_FSTAB=$(mktemp)
    trap 'rm -f "$NEW_FSTAB"' EXIT

    # Nur Zeile mit Mountpoint "/" anfassen; fehlende Optionen anhängen, vorhandene bleiben erhalten.
    awk -v add="$ADD_OPTS" '
        /^[[:space:]]*#/ || NF < 4 { print; next }
        $2 == "/" {
            n = split($4, o, ","); m = split(add, a, ","); out = $4
            for (i = 1; i <= m; i++) {
                found = 0
                for (j = 1; j <= n; j++) if (o[j] == a[i]) found = 1
                if (!found) out = out "," a[i]
            }
            $4 = out
        }
        { print }
    ' "$FSTAB" > "$NEW_FSTAB"

    if cmp -s "$FSTAB" "$NEW_FSTAB"; then
        ok "fstab enthält bereits alle gewünschten Optionen ($ADD_OPTS)."
    else
        log "Geplante Änderung an $FSTAB:"
        diff -u "$FSTAB" "$NEW_FSTAB" || true
        echo
        if confirm "Änderung in $FSTAB übernehmen (mit Backup)?"; then
            backup "$FSTAB"
            run cp "$NEW_FSTAB" "$FSTAB"
            CHANGES+=("fstab: +$ADD_OPTS")
            if ! $DRY_RUN && command -v findmnt >/dev/null 2>&1; then
                findmnt --verify --tab-file "$FSTAB" >/dev/null 2>&1 \
                    && ok "findmnt --verify: fstab ohne Fehler." \
                    || warn "findmnt --verify meldet Hinweise – bitte 'findmnt --verify' prüfen, BEVOR du rebootest."
            fi
        else
            log "fstab unverändert."
        fi
    fi
else
    log "Keine fstab-Änderung nötig/möglich."
fi
echo

# --- 6) Aktivieren -------------------------------------------------------------

log "Schritt 4/4: Konfiguration aktivieren..."
run systemctl daemon-reload 2>/dev/null || true

if [[ ${#CHANGES[@]} -gt 0 ]] && printf '%s\n' "${CHANGES[@]}" | grep -q '^fstab'; then
    if confirm "Root-Dateisystem jetzt remounten (mount -o remount /)?"; then
        if run mount -o remount /; then
            ok "Remount durchgeführt. Aktive Optionen: $(findmnt -n -o OPTIONS / 2>/dev/null || echo '?')"
        else
            err "Remount fehlgeschlagen – fstab prüfen/Backup zurückspielen, NICHT rebooten!"
        fi
    else
        warn "Bitte 'mount -o remount /' ausführen oder rebooten, damit fstab-Änderungen greifen."
    fi
fi

echo
echo "==================================================================="
if [[ ${#CHANGES[@]} -gt 0 ]]; then
    log "Änderungen: $(IFS='; '; echo "${CHANGES[*]}")"
else
    log "Keine Änderungen nötig."
fi
if $REBOOT_REQUIRED; then
    warn "Reboot erforderlich, damit der Kernel-Parameter aktiv wird: sudo reboot"
fi
log "Danach erneut benchmarken (z.B. fio mit --fsync=1) und mit den Vorher-Werten vergleichen."
log "Hinweis: Werte mit barrier=0 sind nicht mit Standard-Setups vergleichbar (keine echte fsync-Durability)."
echo "==================================================================="
