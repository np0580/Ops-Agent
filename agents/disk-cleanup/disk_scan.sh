#!/bin/bash
# disk_scan.sh - read-only disk space report for Red Hat Enterprise Linux 8 and 9.
#
# It never deletes, moves or changes a file, and it writes nothing to disk
# unless you give --csv. It contains no delete command.
#
#   sudo bash disk_scan.sh                      report on screen
#   sudo bash disk_scan.sh --csv /path/list.csv also save the full file list
#
# Options: --top N (default 15), --max-minutes N per file system (default 20),
#          --warn-at N percent used that counts as filling up (default 85),
#          --check (connection and disk level only, no file scan), --emit-csv (used by
#          Invoke-DiskScan.ps1), --list (used by Invoke-DiskCleanup.ps1)
#
# Note for maintainers: no here-documents, here-strings or sort. On RHEL they
# can write temporary files, which fails when the disk is already full.

LC_ALL=C
export LC_ALL
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

TOP=15
MAX_MINUTES=20
WARN_AT=85
CSV_FILE=""
EMIT_CSV=0
LIST_ONLY=0
CHECK_ONLY=0

# Minimum ages in days, from the cleanup rules page.
AGE_TMP=10
AGE_VARTMP=30
AGE_LOGS=15
AGE_CRASH=30

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

is_db_name() { case "$1" in *[dD][bB]*) return 0 ;; esac; return 1; }

human() {
    awk -v b="$1" 'BEGIN { split("B KB MB GB TB PB", u, " "); i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

# ---- Safety: database servers ----------------------------------------------

find_database() {
    local args sid rest f
    # Only the program name counts, not words later in its command line.
    while read -r args rest; do
        case "$args" in
            ora_pmon_*|db_pmon_*|asm_pmon_*|xe_pmon_*|*/tnslsnr|tnslsnr)
                printf 'Oracle Database process: %s' "$args"; return 0 ;;
            */sqlservr|sqlservr)
                printf 'SQL Server process: %s' "$args"; return 0 ;;
        esac
    done < <(ps -eo args=)
    for f in /etc/oratab /var/opt/oracle/oratab; do
        [ -r "$f" ] || continue
        while IFS=: read -r sid rest; do
            case "$sid" in ''|\#*|[[:space:]]*) continue ;; esac
            [ -n "$rest" ] || continue
            printf 'Oracle Database listed in %s: %s' "$f" "$sid"; return 0
        done < "$f"
    done
    if [ -e /opt/mssql/bin/sqlservr ]; then
        printf 'SQL Server installed in /opt/mssql'; return 0
    fi
    return 1
}

# ---- Which file systems are local ------------------------------------------
# Read from the kernel's mount table, so a NAS mount is never opened to find out.

declare -a LOCAL_MP LOCAL_DEV SKIP_MP SKIP_WHY
declare -A LAST_TYPE

is_under_skipped() {
    local p=$1 s
    for s in "${SKIP_MP[@]}"; do
        [ "$p" = "$s" ] && return 0
        case "$p" in "${s%/}"/*) return 0 ;; esac
    done
    return 1
}

on_iscsi() {
    local t
    case "$1" in /dev/*) ;; *) return 1 ;; esac
    while read -r t; do
        [ "$t" = iscsi ] && return 0
    done < <(lsblk -s -n -r -o TRAN "$1" 2>/dev/null)
    return 1
}

read_mounts() {
    local line left right dev root mp fstype src i
    local -a L R a_mp a_type a_src a_dev a_root
    local -A seen
    while IFS= read -r line; do
        left=${line%% - *}; right=${line#* - }
        # shellcheck disable=SC2206
        set -f; L=($left); R=($right); set +f
        dev=${L[2]}; root=${L[3]}
        printf -v mp '%b' "${L[4]}"
        fstype=${R[0]}
        printf -v src '%b' "${R[1]}"
        a_mp+=("$mp"); a_type+=("$fstype"); a_src+=("$src"); a_dev+=("$dev"); a_root+=("$root")
        LAST_TYPE[$mp]=$dev:$fstype
    done < /proc/self/mountinfo

    for i in "${!a_mp[@]}"; do
        case "${a_type[i]}" in
            xfs|ext2|ext3|ext4|btrfs|vfat)
                if on_iscsi "${a_src[i]}"; then
                    SKIP_MP+=("${a_mp[i]}"); SKIP_WHY+=("network storage (iSCSI)")
                fi ;;
            nfs|nfs4|cifs|smb3|smbfs|autofs|ceph|glusterfs|gfs2|lustre|afs|9p|fuse|fuse.*|fuseblk)
                SKIP_MP+=("${a_mp[i]}"); SKIP_WHY+=("network storage (${a_type[i]})") ;;
        esac
    done
    # A whole file system first, then bind mounts of one, so each is counted once.
    local pass
    for pass in 1 2; do
        for i in "${!a_mp[@]}"; do
            case "${a_type[i]}" in xfs|ext2|ext3|ext4|btrfs|vfat) ;; *) continue ;; esac
            [ "$pass" = 1 ] && [ "${a_root[i]}" != / ] && continue
            [ -n "${seen[${a_dev[i]}]}" ] && continue
            # Something else may be mounted on top of this one.
            [ "${LAST_TYPE[${a_mp[i]}]}" = "${a_dev[i]}:${a_type[i]}" ] || continue
            is_under_skipped "${a_mp[i]}" && continue
            seen[${a_dev[i]}]=1
            LOCAL_MP+=("${a_mp[i]}"); LOCAL_DEV+=("${a_dev[i]}")
        done
    done
}

# True when PATH is a real directory on a local disk, with no link on the way.
safe_dir() {
    local p=$1 part="" piece m best="" bestok=0
    local -a pieces
    is_under_skipped "$p" && return 1
    for m in "${!LAST_TYPE[@]}"; do
        if [ "$m" = / ] || [ "$p" = "$m" ] || [[ "$p" == "$m"/* ]]; then
            [ ${#m} -gt ${#best} ] && best=$m
        fi
    done
    case "${LAST_TYPE[$best]##*:}" in xfs|ext2|ext3|ext4|btrfs|vfat|overlay) bestok=1 ;; esac
    [ "$bestok" = 1 ] || return 1
    set -f; local IFS=/; pieces=($p); set +f
    for piece in "${pieces[@]}"; do
        [ -n "$piece" ] || continue
        part="$part/$piece"
        [ -L "$part" ] && return 1
        [ -d "$part" ] || return 1
    done
    return 0
}

# ---- Suggestions -------------------------------------------------------------
# One line per file: category, method, bytes, modified day, modified seconds, path (tabs between)

NOT_PROTECTED=( ! -iname '*.mdf' ! -iname '*.ndf' ! -iname '*.ldf' ! -iname '*.bak'
                ! -iname '*.trn' ! -iname '*.dbf' ! -iname '*.dmp' ! -path '*[[:cntrl:]]*' )

list_old() {   # category method days directory [find tests...]
    local cat=$1 method=$2 days=$3 dir=$4; shift 4
    # Log rotation renames files and so resets their change time; use the
    # modified time alone for logs, and both times for everything else.
    local age=( -mmin +$((days * 1440)) )
    [ "$cat" = "Rotated logs" ] || age+=( -cmin +$((days * 1440)) )
    safe_dir "$dir" || return 0
    find -P "$dir" -xdev "${PRUNE[@]}" \
        -type d \( -name 'systemd-private-*' -o -path /var/log/audit -o -path /var/log/journal \) -prune -o \
        -type f "${age[@]}" "${NOT_PROTECTED[@]}" "$@" \
        -printf "$cat\t$method\t%s\t%TY-%Tm-%Td\t%Ts\t%p\n" 2>/dev/null
}

candidates() {
    local PRUNE=() s
    for s in "${SKIP_MP[@]}"; do PRUNE+=( -path "$s" -prune -o ); done
    list_old "Temporary files" delete "$AGE_TMP" /tmp
    list_old "Temporary files" delete "$AGE_VARTMP" /var/tmp
    # Login and security logs stay out, along with /var/log/audit.
    list_old "Rotated logs" delete "$AGE_LOGS" /var/log \
        ! -name 'secure*' ! -name 'btmp*' ! -name 'wtmp*' ! -name 'lastlog*' \
        ! -name 'faillog*' ! -name 'sudo*' ! -name 'audit*' \
        -regextype posix-extended -regex '.*(\.(gz|xz|bz2|zst)|\.[0-9]+|-[0-9]{8})'
    if safe_dir /var/log/journal; then
        find -P /var/log/journal -xdev -type f -name '*@*.journal*' -mmin +$((AGE_LOGS * 1440)) \
            ! -path '*[[:cntrl:]]*' \
            -printf 'System journal\tjournalctl --vacuum-time='"$AGE_LOGS"'d\t%s\t%TY-%Tm-%Td\t%Ts\t%p\n' 2>/dev/null
    fi
    if safe_dir /var/cache/dnf; then
        find -P /var/cache/dnf -xdev -type f ! -path '*[[:cntrl:]]*' \
            -printf 'Package cache\tdnf clean all\t%s\t%TY-%Tm-%Td\t%Ts\t%p\n' 2>/dev/null
    fi
    list_old "Crash dumps" delete "$AGE_CRASH" /var/crash
}

# Drop anything a running program has open. Reads link names only.
drop_open_files() {
    awk -F '\t' '
        FILENAME == "-" { if (!($6 in open)) print; next }
        { open[$0] = 1 }' <(find /proc/[0-9]*/fd -type l -printf '%l\n' 2>/dev/null) -
}

to_csv() {
    awk -F '\t' 'BEGIN { print "Server,Category,Method,SizeBytes,Modified,Path" }
        function q(s) { gsub(/"/, "\"\"", s); return "\"" s "\"" }
        NF == 6 { p = $6
                  print q(host) "," q($1) "," q($2) "," $3 "," $4 "," q(p) }' host="$HOST" -
}

# ---- Report ------------------------------------------------------------------

check_levels() {   # one line per disk
    local mp blocks bfree bavail pct
    for mp in "${LOCAL_MP[@]}"; do
        read -r blocks bfree bavail < <(stat -f -c '%b %f %a' -- "$mp" 2>/dev/null)
        [ -n "$blocks" ] && [ "$blocks" -gt 0 ] || continue
        pct=$(used_percent "$blocks" "$bfree" "$bavail")
        if [ "$pct" -ge "$WARN_AT" ]; then printf '  WARNING: %s is %s%% full\n' "$mp" "$pct"
        else printf '  %s is %s%% full\n' "$mp" "$pct"; fi
    done
}

used_percent() {   # rounded up, the way df shows it
    local used=$(( $1 - $2 )) all=$(( $1 - $2 + $3 ))
    [ "$all" -gt 0 ] || { echo 0; return; }
    echo $(( (used * 100 + all - 1) / all ))
}

report_usage() {
    local i mp bs blocks bfree bavail inodes ifree
    printf '%-28s %10s %10s %10s %6s %7s\n' "Mounted on" Size Used Free "Used%" "Inode%"
    for mp in "${LOCAL_MP[@]}"; do
        read -r bs blocks bfree bavail inodes ifree < <(stat -f -c '%S %b %f %a %c %d' -- "$mp" 2>/dev/null)
        [ -n "$blocks" ] && [ "$blocks" -gt 0 ] || continue
        local used=$(( (blocks - bfree) * bs )) ip="-"
        [ "$inodes" -gt 0 ] && ip="$(( (inodes - ifree) * 100 / inodes ))%"
        local pct flag=""
        pct=$(used_percent "$blocks" "$bfree" "$bavail")
        [ "$pct" -ge "$WARN_AT" ] && flag="  <-- WARNING: $WARN_AT% or more"
        printf '%-28s %10s %10s %10s %5s%% %7s%s\n' "$mp" "$(human $((blocks * bs)))" "$(human $used)" \
            "$(human $((bavail * bs)))" "$pct" "$ip" "$flag"
    done
}

report_biggest() {   # one walk of one file system; nothing is sorted on disk
    local mp=$1 s PRUNE=()
    for s in "${SKIP_MP[@]}"; do PRUNE+=( -path "$s" -prune -o ); done
    { timeout -k 10 "$((MAX_MINUTES * 60))" \
        find -P "$mp" -xdev "${PRUNE[@]}" -printf '%y %b %n %i %TY-%Tm-%Td %p\0' 2>/dev/null
      printf 'END %s\0' "$?"; } |
    awk -v top="$TOP" -v mp="$mp" '
        BEGIN { RS = "\0"; base = (mp == "/" ? "" : mp) }
        function hum(b,  i) { i = 1; while (b >= 1024 && i < 6) { b /= 1024; i++ }
            return sprintf("%.1f %s", b, substr("B KBMBGBTBPB", i * 2 - 1, 2)) }
        function clean(s) { gsub(/[[:cntrl:]]/, "?", s); return s }
        $1 == "END" { rc = $2; next }
        {
            type = $1; size = $2 * 512; day = $5
            if ($3 > 1 && type != "d") { if ($4 in seen) next; seen[$4] = 1 }
            match($0, /^[^ ]+ [^ ]+ [^ ]+ [^ ]+ [^ ]+ /); path = substr($0, RLENGTH + 1)
            rel = substr(path, length(base) + 2)
            n = split(rel, part, "/"); if (type != "d") n--
            d = base
            for (i = 1; i <= n && i <= 3; i++) { d = d "/" part[i]; sum[d] += size }
            if (type == "f" && (nf < top || size > fsz[nf])) {
                if (nf < top) nf++
                for (j = nf; j > 1 && fsz[j-1] < size; j--) { fsz[j] = fsz[j-1]; fp[j] = fp[j-1]; fd[j] = fd[j-1] }
                fsz[j] = size; fp[j] = path; fd[j] = day
            }
        }
        END {
            for (d in sum) if (nd < top || sum[d] > dsz[nd]) {
                if (nd < top) nd++
                for (j = nd; j > 1 && dsz[j-1] < sum[d]; j--) { dsz[j] = dsz[j-1]; dp[j] = dp[j-1] }
                dsz[j] = sum[d]; dp[j] = d
            }
            print "  Largest folders (up to 3 levels deep; a folder includes the ones inside it)"
            for (i = 1; i <= nd; i++) printf "    %10s  %s\n", hum(dsz[i]), clean(dp[i])
            print "  Largest files"
            for (i = 1; i <= nf; i++) printf "    %10s  %s  %s\n", hum(fsz[i]), fd[i], clean(fp[i])
            if (rc == 124 || rc == 137) print "  INCOMPLETE: stopped at the time limit. Use --max-minutes to allow more."
            else if (rc != 0) print "  Some folders could not be read, so sizes may be low."
        }'
}

report_deleted_open() {   # space held by files that were deleted but are still open
    local fd target path size total=0 n=0 pid name
    local -A seen
    while IFS=$'\t' read -r fd target; do
        path=${target% (deleted)}
        case "$path" in /memfd:*|/dev/*|/SYSV*|/proc/*) continue ;; /*) ;; *) continue ;; esac
        is_under_skipped "$path" && continue
        read -r size name < <(stat -L -c '%b %d:%i' "$fd" 2>/dev/null)
        [ -n "$size" ] && [ -z "${seen[$name]}" ] || continue
        seen[$name]=1
        size=$((size * 512)); [ "$size" -ge 104857600 ] || continue
        pid=${fd#/proc/}; pid=${pid%%/*}
        [ "$n" = 0 ] && printf '\nDELETED FILES STILL HELD OPEN (space returns when the program restarts)\n'
        n=$((n + 1)); total=$((total + size))
        printf '    %10s  process %s (%s)  %s\n' "$(human "$size")" "$pid" \
            "$(tr -d '[:cntrl:]' < "/proc/$pid/comm" 2>/dev/null)" "${path//[[:cntrl:]]/?}"
    done < <(find /proc/[0-9]*/fd -type l -lname '* (deleted)' -printf '%p\t%l\n' 2>/dev/null)
    return 0
}

report_candidates() {
    printf '%s\n' "$1" | awk -F '\t' '
        function hum(b,  i) { i = 1; while (b >= 1024 && i < 6) { b /= 1024; i++ }
            return sprintf("%.1f %s", b, substr("B KBMBGBTBPB", i * 2 - 1, 2)) }
        NF == 6 {
            c = $1; if (!(c in cnt)) { order[++k] = c; how[c] = $2 }
            cnt[c]++; sum[c] += $3; all += $3; files++
            m = (cnt[c] < 5 ? cnt[c] : 5)
            if (cnt[c] <= 5 || $3 > s[c, 5]) {
                for (j = m; j > 1 && s[c, j-1] < $3; j--) { s[c, j] = s[c, j-1]; t[c, j] = t[c, j-1] }
                s[c, j] = $3; t[c, j] = $4 "  " $6
            }
        }
        END {
            if (!files) { print "  Nothing on this server matches the cleanup rules."; exit }
            for (i = 1; i <= k; i++) { c = order[i]
                printf "  %-18s %10s in %d files  (method: %s)\n", c, hum(sum[c]), cnt[c], how[c]
                for (j = 1; j <= 5 && j <= cnt[c]; j++) printf "      %10s  %s\n", hum(s[c, j]), t[c, j]
                if (cnt[c] > 5) printf "      ... and %d more, all named in the CSV list\n", cnt[c] - 5
            }
            printf "  TOTAL that could be freed: about %s in %d files\n", hum(all), files
        }'
}

os_name() {
    local k v
    while IFS='=' read -r k v; do
        [ "$k" = PRETTY_NAME ] && { v=${v%\"}; printf '%s' "${v#\"}"; return; }
    done < /etc/os-release
}

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --top) TOP=$2; shift 2 ;;
            --max-minutes) MAX_MINUTES=$2; shift 2 ;;
            --warn-at) WARN_AT=$2; shift 2 ;;
            --csv) CSV_FILE=$2; shift 2 ;;
            --emit-csv) EMIT_CSV=1; shift ;;
            --check) CHECK_ONLY=1; shift ;;
            --list) LIST_ONLY=1; shift ;;
            *) die "Unknown option: $1" ;;
        esac
    done
    case "$TOP$MAX_MINUTES$WARN_AT" in *[!0-9]*|'') die "--top, --max-minutes and --warn-at need whole numbers" ;; esac

    local why tool
    # Without these the safety checks would see nothing, so stop instead.
    for tool in ps find gawk stat; do command -v "$tool" >/dev/null || die "$tool is missing on this server"; done
    HOST=$(uname -n)
    if is_db_name "$HOST"; then
        printf 'SKIPPED: %s has "DB" in its name. Nothing was scanned.\n' "$HOST"; exit 3
    fi
    if why=$(find_database); then
        printf 'SKIPPED: %s looks like a database server (%s). Nothing was scanned.\n' "$HOST" "$why"; exit 3
    fi
    if [ "$CHECK_ONLY" = 1 ]; then
        printf 'OK: %s, %s, connected as %s\n' "$HOST" "$(os_name)" "$(id -un)"
        read_mounts
        check_levels; exit 0
    fi
    [ -z "$CSV_FILE" ] || [ ! -e "$CSV_FILE" ] || die "$CSV_FILE already exists; choose a new name"

    renice -n 19 $$ >/dev/null 2>&1
    ionice -c 3 -p $$ >/dev/null 2>&1
    read_mounts

    if [ "$LIST_ONLY" = 1 ]; then
        candidates | drop_open_files | awk '{ print "ITEM\t" $0; n++ } END { print "ITEMS\t" n + 0 }'
        exit 0
    fi

    printf 'DISK SPACE REPORT (read-only, nothing was changed)\n'
    printf 'Server: %s   System: %s   Date: %s\n' "$HOST" "$(os_name)" "$(date '+%Y-%m-%d %H:%M %Z')"
    [ "$(id -u)" = 0 ] || printf 'WARNING: not running as root. Some folders and open files are not visible, so this report is incomplete.\n'
    printf '\nDISK USAGE\n'
    report_usage
    local i list
    for i in "${!SKIP_MP[@]}"; do
        case "${SKIP_MP[i]}" in /proc/*|/sys/*|/dev/*|/run/*) continue ;; esac
        printf '%-28s not scanned: %s\n' "${SKIP_MP[i]}" "${SKIP_WHY[i]}"
    done
    printf '\nWHAT IS USING THE SPACE\n'
    for i in "${!LOCAL_MP[@]}"; do
        printf '%s\n' "${LOCAL_MP[i]}"
        report_biggest "${LOCAL_MP[i]}"
    done
    report_deleted_open
    list=$(candidates | drop_open_files)
    printf '\nSUGGESTED DELETIONS (nothing is deleted without approval)\n'
    report_candidates "$list"
    if [ -n "$CSV_FILE" ]; then
        printf '%s\n' "$list" | to_csv > "$CSV_FILE" || die "Could not write $CSV_FILE"
        printf '\nFull file list: %s\n' "$CSV_FILE"
    fi
    if [ "$EMIT_CSV" = 1 ]; then
        printf '=====CSV=====\n'
        printf '%s\n' "$list" | to_csv
    fi
    exit 0
}

main "$@"; exit $?
