#!/bin/bash
# service_control.sh - runs on a Red Hat 8/9 server, sent there over ssh by
# Invoke-ServiceControl.ps1. It is not copied to the server and saves nothing.
#
#   inspect UNIT                         read only
#   act start|stop|restart UNIT MINUTES APPROVED
#       APPROVED is the comma-separated list of other services that the person
#       saw and approved. If the list is different now, nothing is changed.
#
# Only one command uses sudo: systemctl --no-block start|stop|restart UNIT
# The line after this script on standard input is the sudo password, or empty.

main() {
    export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
    local mode=$1 action unit minutes approved pw
    IFS= read -r pw
    pw=${pw%$'\r'}

    case "$(uname -n)" in *[dD][bB]*) say skip 'the server has "DB" in its name'; return 3 ;; esac
    local db; db=$(find_database) && { say skip "it looks like a database server ($db)"; return 3; }

    case "$mode" in
        inspect) unit=$2 ;;
        act) action=$2 unit=$3 minutes=$4 approved=$5 ;;
        *) say error 'unknown request'; return 2 ;;
    esac
    [ "$(prop LoadState "$unit")" = loaded ] || {
        say error "$unit cannot be used on this server (systemd says: $(prop LoadState "$unit"))"; return 2; }
    unit=$(prop Id "$unit")   # the real name, if an alias was given

    if [ "$mode" = inspect ]; then describe "$unit"; return 0; fi
    change
}

say() { printf 'OPS|%s|%s\n' "$1" "$2"; }
prop() { systemctl show -p "$1" --value -- "$2" 2>/dev/null; }

find_database() {
    local cmd rest f
    while read -r cmd rest; do
        case "$cmd" in
            ora_pmon_*|db_pmon_*|asm_pmon_*|xe_pmon_*|*/tnslsnr|tnslsnr|*/sqlservr|sqlservr)
                printf 'process %s' "$cmd"; return 0 ;;
        esac
    done < <(ps -eo args=)
    for f in /etc/oratab /var/opt/oracle/oratab; do
        [ -r "$f" ] && grep -Eq '^[^#[:space:]:]+:.' "$f" && { printf 'listed in %s' "$f"; return 0; }
    done
    return 1
}

# Running services that systemd stops or restarts together with this one.
affected() {
    local todo=("$1") seen=" $1 " u d
    while [ ${#todo[@]} -gt 0 ]; do
        u=${todo[0]}; todo=("${todo[@]:1}")
        for d in $(prop RequiredBy "$u") $(prop BoundBy "$u") $(prop ConsistsOf "$u"); do
            case "$seen" in *" $d "*) continue ;; esac
            seen="$seen$d "
            case "$d" in *.service) ;; *) continue ;; esac
            [ "$(prop ActiveState "$d")" = active ] || continue
            todo+=("$d"); printf '%s\n' "$d"
        done
    done | sort
}

describe() {
    local d
    say name "$1"
    say state "$(prop ActiveState "$1")/$(prop SubState "$1")"
    say since "$(prop StateChangeTimestamp "$1")"
    say startup "$(prop UnitFileState "$1")"
    for d in $(affected "$1"); do say dependent "$d"; done
}

run_systemctl() {
    local cmd=(/usr/bin/systemctl --no-block "$action" "$unit")
    if [ "$(id -u)" = 0 ]; then "${cmd[@]}"
    elif [ -n "$pw" ]; then printf '%s\n' "$pw" | sudo -S -p '' "${cmd[@]}"
    else sudo -n "${cmd[@]}"; fi </dev/null
}

# Prints the main process id when the service is up with nothing pending.
# A restart only counts if it became active again after we asked for it.
is_up() {
    local job; job=$(prop Job "$1")
    [ "$(prop ActiveState "$1")" = active ] && [ "${job:-0}" = 0 ] || return 1
    [ "$action" != restart ] || [ "$(prop ActiveEnterTimestampMonotonic "$1")" != "${was_up[$1]}" ] || return 1
    prop MainPID "$1"
}

change() {
    local now others s pids last='' good=0 deadline
    declare -gA was_up
    others=$(affected "$unit" | paste -sd, -)
    [ "$action" = start ] && others=''
    # Both sides are sorted here, so the caller's sort order does not matter.
    approved=$(printf '%s\n' "${approved//,/$'\n'}" | sort | paste -sd, -)
    if [ "$others" != "$approved" ]; then
        say error 'the services that depend on it changed after you approved, so nothing was done. Run it again'
        return 2
    fi
    for s in "$unit" ${others//,/ }; do was_up[$s]=$(prop ActiveEnterTimestampMonotonic "$s"); done
    deadline=$((SECONDS + minutes * 60))
    if ! run_systemctl; then
        say error "systemctl $action was refused. Check that this account may run it with sudo"
        describe "$unit"; return 2
    fi

    while [ $SECONDS -lt $deadline ]; do
        if [ "$action" = stop ]; then
            now=$(prop ActiveState "$unit")
            case "$now" in inactive|failed)
                say result ok; describe "$unit"; return 0 ;;
            esac
            sleep 2; continue
        fi
        # Up means: this service and the others, three checks in a row, 5
        # seconds apart, with the same process ids. That catches crash loops.
        pids=''
        for s in "$unit" ${others//,/ }; do
            now=$(is_up "$s") || { pids=''; break; }
            pids="$pids$s=$now "
        done
        if [ -n "$pids" ] && [ "$pids" = "$last" ]; then good=$((good + 1)); else good=0; fi
        [ -n "$pids" ] && [ $good -ge 2 ] && { say result ok; describe "$unit"; return 0; }
        [ "$(prop ActiveState "$unit")" = failed ] && break
        last=$pids
        sleep 5
    done
    say result failed
    describe "$unit"
    for s in ${others//,/ }; do say note "$s is $(prop ActiveState "$s")"; done
    return 1
}

main "$@"; exit $?
