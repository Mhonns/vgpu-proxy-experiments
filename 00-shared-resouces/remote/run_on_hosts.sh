#!/usr/bin/env bash
# Copy a script to many machines over ssh and run it on all of them at the same time.
#   run_on_hosts.sh [options] SCRIPT [ARGS...]
#
# Hosts (at least one):
#   -H "HOST ..."      hosts, separated by spaces or new lines; user@host works
#   -f FILE            hosts from a file, one or more per line, # starts a comment; - is stdin
# What to do (default: run SCRIPT, wait for it, and exit 1 if it failed anywhere):
#   --detach           start SCRIPT in the background and return: for servers.
#                      Its output goes to ~/SCRIPT.log on each host
#   --wait-port PORT   with --detach: then wait until every host answers on PORT
#   --wait-secs S      how long --wait-port waits (default 1800)
#   --stop             stop the SCRIPT that --detach started
# ssh:
#   -u USER            log in as USER
#   -e NAME=VALUE      environment variable for SCRIPT (repeat for more)
#   -o OPTION          ssh option, as in ssh -o (repeat for more)
#   --any-host-key     skip the host key check, for VMs that are often recreated.
#                      Do not use it for machines on a network you do not control
#
# SCRIPT is copied to the home folder of each host and run there with bash.
# Logins must work without a password (ssh key). Example, llama.cpp on every
# vgpu-proxy VM:
#   run_on_hosts.sh -u ubuntu --any-host-key -H "$(spawn_vms.sh ips)" \
#       --detach --wait-port 8000 load_llamacpp.sh
set -euo pipefail
die() { echo "error: $*" >&2; exit 1; }
usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

hosts=() envs=() ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10) mode=wait port="" wait_secs=1800
while (( $# )); do
    case "$1" in
        -H) [[ $# -ge 2 ]] || die "-H needs hosts"; read -ra h <<< "$(tr '\n' ' ' <<< "$2")"; hosts+=("${h[@]}"); shift 2 ;;
        -f) [[ $# -ge 2 ]] || die "-f needs a file"
            [[ $2 == - || -r $2 ]] || die "cannot read $2"
            while read -r line; do read -ra h <<< "${line%%#*}"; hosts+=("${h[@]}"); done < <(cat -- "$2")
            shift 2 ;;
        -u) [[ $# -ge 2 ]] || die "-u needs a user"; ssh_opts+=(-l "$2"); shift 2 ;;
        -e) [[ ${2:-} =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || die "-e needs NAME=VALUE"; envs+=("$2"); shift 2 ;;
        -o) [[ $# -ge 2 ]] || die "-o needs an option"; ssh_opts+=(-o "$2"); shift 2 ;;
        --any-host-key) ssh_opts+=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR); shift ;;
        --detach) mode=detach; shift ;;
        --stop) mode=stop; shift ;;
        --wait-port) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--wait-port needs a port"; port="$2"; shift 2 ;;
        --wait-secs) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--wait-secs needs seconds"; wait_secs="$2"; shift 2 ;;
        -h|--help) usage ;;
        --) shift; break ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *) break ;;
    esac
done
(( $# )) || usage 1
script="$1"; shift
[[ -f $script ]] || die "no such script: $script"
name="$(basename -- "$script")"
[[ $name =~ ^[A-Za-z0-9._-]+$ ]] || die "rename the script: only letters, digits and . _ - work in its name"
(( ${#hosts[@]} )) || die "no hosts; give -H or -f"
[[ -z $port || $mode == detach ]] || die "--wait-port works only with --detach"

# Everything below runs in the remote shell, so every value is quoted for it.
exports="" args=""
for e in "${envs[@]}"; do exports+="export ${e%%=*}=$(printf %q "${e#*=}"); "; done
(( $# )) && args="$(printf ' %q' "$@")"
q_name="$(printf %q "$name")"
# The pid file survives a reboot, and the new boot can give its pid to another process.
# So it counts only together with the boot ID that --detach saved next to it.
boot_id=/proc/sys/kernel/random/boot_id
pid_alive="cd && [ -f $q_name.pid ] && cmp -s $q_name.boot $boot_id && kill -0 \"\$(cat $q_name.pid)\" 2>/dev/null"
copy="cd && cat > $q_name.tmp && chmod +x $q_name.tmp && mv $q_name.tmp $q_name"
case $mode in
    wait)   remote="$copy && { $exports exec bash ./$q_name$args; } < /dev/null" ;;
    detach) remote="if $pid_alive; then echo \"already running (pid \$(cat $q_name.pid)); use --stop first\"; exit 1; fi
                    $copy && { $exports setsid bash ./$q_name$args > $q_name.log 2>&1 < /dev/null & echo \$! > $q_name.pid; cat $boot_id > $q_name.boot; }
                    echo \"started, pid \$(cat $q_name.pid), log ~/$q_name.log\"" ;;
    stop)   remote="if $pid_alive; then pid=\$(cat $q_name.pid); kill -- -\$pid 2>/dev/null || kill \$pid
                        for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 \$pid 2>/dev/null || break; sleep 1; done
                        kill -0 \$pid 2>/dev/null && kill -9 -- -\$pid 2>/dev/null; echo stopped
                    else echo 'not running'; fi; cd && rm -f $q_name.pid $q_name.boot" ;;
esac

on_host() {
    local host="$1" addr="${1#*@}" waited=0
    if [[ $mode == stop ]]; then ssh "${ssh_opts[@]}" "$host" "$remote" < /dev/null; return; fi
    ssh "${ssh_opts[@]}" "$host" "$remote" < "$script" || return
    [[ -n $port ]] || return 0
    until timeout 2 bash -c "</dev/tcp/$addr/$port" 2>/dev/null; do
        (( waited < wait_secs )) || { echo "port $port does not answer after ${wait_secs}s"; return 1; }
        if (( waited % 30 == 0 )) && ! ssh "${ssh_opts[@]}" "$host" "$pid_alive" < /dev/null; then
            echo "$name stopped before port $port answered; end of ~/$name.log:"
            ssh "${ssh_opts[@]}" "$host" "tail -n 20 ~/$q_name.log" < /dev/null || true
            return 1
        fi
        sleep 5; waited=$(( waited + 5 ))
    done
    echo "port $port answers"
}

status_dir="$(mktemp -d)"
trap 'rm -rf -- "$status_dir"' EXIT
for i in "${!hosts[@]}"; do
    (
        set +e
        on_host "${hosts[$i]}" 2>&1 | sed -u "s|^|[${hosts[$i]}] |"
        echo "${PIPESTATUS[0]}" > "$status_dir/$i"
    ) &
done
wait

failed=()
for i in "${!hosts[@]}"; do [[ $(cat "$status_dir/$i" 2>/dev/null) == 0 ]] || failed+=("${hosts[$i]}"); done
if (( ${#failed[@]} )); then
    echo "failed on ${#failed[@]} of ${#hosts[@]} host(s): ${failed[*]}" >&2
    exit 1
fi
echo "done on all ${#hosts[@]} host(s)"
