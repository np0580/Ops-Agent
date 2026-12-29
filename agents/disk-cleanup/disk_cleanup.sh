# disk_cleanup.sh - deletes approved files on a Red Hat 8/9 server.
# Not run by itself: Invoke-DiskCleanup.ps1 joins it to disk_scan.sh, whose
# safety checks it uses, and sends both over ssh. It is not saved on the server.
#
# ITEMS_B64 holds one line per approved file: bytes TAB modified seconds TAB path.
# Every file is checked again here; the list it was given is not trusted.
# It answers "KEPT<tab>number<tab>why" or "GONE<tab>number" for each one.

keep_reason() {   # SIZE STAMP PATH; deletes the file, or prints why it was kept
    local size=$1 stamp=$2 path=$3 root days name dir now kind s m c low
    case "$path" in
        *//*|*/./*|*/../*|*/..|*/.|*[[:cntrl:]]*) echo 'the path is not a plain file path'; return ;;
        /var/tmp/*) root=/var/tmp; days=$AGE_VARTMP ;;
        /tmp/*) root=/tmp; days=$AGE_TMP ;;
        /var/log/audit/*|/var/log/journal/*) echo 'it is outside the cleanup folders'; return ;;
        /var/log/*) root=/var/log; days=$AGE_LOGS ;;
        /var/crash/*) root=/var/crash; days=$AGE_CRASH ;;
        *) echo 'it is outside the cleanup folders'; return ;;
    esac
    name=${path##*/}; dir=${path%/*}; low=${name,,}
    case "$path" in */systemd-private-*) echo 'it belongs to a running service'; return ;; esac
    case "$low" in *.mdf|*.ndf|*.ldf|*.bak|*.trn|*.dbf|*.dmp) echo 'that file type is protected'; return ;; esac
    if [ "$root" = /var/log ]; then
        case "$name" in secure*|btmp*|wtmp*|lastlog*|faillog*|sudo*|audit*) echo 'login and security logs are kept'; return ;; esac
        [[ $name =~ (\.(gz|xz|bz2|zst)|\.[0-9]+|-[0-9]{8})$ ]] || { echo 'it is not a rotated log'; return; }
    fi
    safe_dir "$dir" || { echo 'its folder is gone, is a link, or is not on a local disk'; return; }
    # Work from inside the folder, so nobody can swap a folder for a link between
    # the check and the deletion.
    cd -P -- "$dir" 2>/dev/null && [ "$PWD" = "$dir" ] || { echo 'its folder changed'; return; }
    [ "$(stat -c %d .)" = "$(stat -c %d "$root")" ] || { echo 'it is on another file system'; return; }
    [ -e "./$name" ] || [ -L "./$name" ] || { echo 'it was already gone'; return; }
    IFS='|' read -r kind s m c < <(stat -c '%F|%s|%Y|%Z' -- "./$name" 2>/dev/null)
    case "$kind" in 'regular file'|'regular empty file') ;; *) echo 'it is a link or a folder'; return ;; esac
    [ "$s" = "$size" ] && [ "$m" = "$stamp" ] || { echo 'it changed after you approved it'; return; }
    now=$(date +%s)
    [ $((now - m)) -gt $((days * 86400)) ] || { echo "it is newer than $days days"; return; }
    [ "$root" = /var/log ] || [ $((now - c)) -gt $((days * 86400)) ] || { echo "it is newer than $days days"; return; }
    [ -z "${OPEN[$path]}" ] || { echo 'a program has it open'; return; }
    unlink "./$name" 2>/dev/null || { echo 'the system refused to delete it'; return; }
}

free_bytes() {
    local bs avail
    read -r bs avail < <(stat -f -c '%S %a' -- "$1" 2>/dev/null)
    echo $(( ${bs:-0} * ${avail:-0} ))
}

cleanup() {
    local why n=0 size stamp path fd
    HOST=$(uname -n)
    is_db_name "$HOST" && { printf 'SKIPPED: the server has "DB" in its name\n'; exit 3; }
    why=$(find_database) && { printf 'SKIPPED: it looks like a database server (%s)\n' "$why"; exit 3; }
    [ "$(id -u)" = 0 ] || die 'root rights are needed'
    read_mounts
    declare -A OPEN
    while IFS= read -r fd; do [ -n "$fd" ] && OPEN[$fd]=1; done < <(find /proc/[0-9]*/fd -type l -printf '%l\n' 2>/dev/null)
    printf 'BEFORE\t%s\n' "$(free_bytes "$AREA")"
    while IFS=$'\t' read -r size stamp path; do
        [ -n "$path" ] || continue
        n=$((n + 1))
        why=$(keep_reason "$size" "$stamp" "$path")
        if [ -n "$why" ]; then printf 'KEPT\t%s\t%s\n' "$n" "$why"; else printf 'GONE\t%s\n' "$n"; fi
    done < <(printf '%s' "$ITEMS_B64" | base64 -d)
    printf 'AFTER\t%s\n' "$(free_bytes "$AREA")"
    printf 'END\t%s\n' "$n"
    exit 0
}
