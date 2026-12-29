#!/bin/bash
# Test a native Windows iperf3.exe against a Linux iperf3, in both directions.
#
# Usage: contrib/windows/interop.sh --linux COMMAND [options]
#            [windows-server|linux-server]
#
#   --linux COMMAND         runs the Linux iperf3, for example
#                           "wsl.exe -d Ubuntu --exec /tmp/iperf/src/iperf3".
#                           The last word is iperf3; the words before it must run
#                           any Linux program. It is split at spaces.
#   --linux-address ADDR    where Windows reaches Linux (default 127.0.0.1)
#   --windows-address ADDR  where Linux reaches Windows (default 127.0.0.1)
#   --require-auth          fail, instead of SKIP, if the logins cannot be tested
#   --exe PATH              the Windows exe (default dist/windows-x86_64/iperf3.exe)
#
# windows-server: the server runs on Windows, the clients on Linux.
# linux-server: the other way round. Without either, both are run. Each server
# listens on its own side's address only; if that of Windows is not 127.0.0.1,
# Windows Firewall may ask about the server.
#
# Every run prints PASS, FAIL or SKIP. The exit code is 1 if any run failed.
# A Linux server in WSL 1 cannot take several UDP streams, so those runs are
# skipped there.
# The login runs read the server's debug messages, so the Linux iperf3 should be
# built from the same commit: an older one may word them differently.
# The two runs with delay (tcp-delay, tcp-delay-reverse) have Linux hold back, for
# 100 ms, every packet that it sends on the interface of the test, for as long as
# they take. They need tc with netem and root on the Linux side (with WSL 2:
# "wsl.exe -d Ubuntu -u root --exec ..."), and an address that is not loopback.

usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; }
stop() { echo "interop.sh: $*" >&2; exit 2; }

root=$(cd "$(dirname "$0")/../.." && pwd) || exit 2
exe=$root/dist/windows-x86_64/iperf3.exe
linux_command=
linux_address=127.0.0.1
windows_address=127.0.0.1
require_auth=
modes="linux-server windows-server"
while [ $# -gt 0 ]; do
    case $1 in
        --linux | --linux-address | --windows-address | --exe)
            [ $# -ge 2 ] || stop "$1 needs a value" ;;
    esac
    case $1 in
        --linux) linux_command=$2; shift ;;
        --linux-address) linux_address=$2; shift ;;
        --windows-address) windows_address=$2; shift ;;
        --exe) exe=$2; shift ;;
        --require-auth) require_auth=1 ;;
        windows-server | linux-server) modes=$1 ;;
        -h | --help) usage; exit 0 ;;
        *) stop "unknown argument '$1' (see --help)" ;;
    esac
    shift
done
read -ra prefix <<<"$linux_command"
[ ${#prefix[@]} -gt 0 ] || stop "--linux COMMAND is required (see --help)"
linux_iperf=${prefix[${#prefix[@]}-1]}
unset "prefix[${#prefix[@]}-1]"
case $exe in /* | ?:*) ;; *) exe=$PWD/$exe ;; esac
[ -x "$exe" ] || stop "$exe not found; run contrib/windows/build.sh first"

# linux PROGRAM [arguments]: run a program on the Linux side, for $limit seconds
# at the most (default 30), so that a hung wsl.exe cannot hang the script.
linux() { (linux_exec "$@"); }

# The same, replacing the shell. After "linux_exec ... &", $! is then the program
# to kill, not a subshell that would leave it running. Git Bash and MSYS2 must
# not turn Linux paths into Windows paths.
linux_exec() {
    [ ${#prefix[@]} -eq 0 ] || export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
    exec timeout --foreground -k 5 "${limit:-30}" ${prefix[@]+"${prefix[@]}"} "$@"
}

# linux_admin PROGRAM [arguments]: the same, for a program that may be in sbin,
# which is not always in the PATH that a program started from Windows gets.
linux_admin() { linux sh -c 'PATH=$PATH:/usr/sbin:/sbin; "$@"' sh "$@"; }

# win_path FILE: a path that the Windows exe can open
win_path() { if command -v cygpath >/dev/null; then cygpath -m "$1"; else echo "$1"; fi; }

# ---------------------------------------------------------------- cleaning up

server=         # the job that runs the server
client=         # the job that runs the client
tmp=
linux_tmp=
credentials=    # set once the keys and the user file are on both sides
delayed_dev=    # the Linux interface that delays what it sends, while it does
server_options=()
unset password    # set only for the runs with a login

# printed_pid FILE: the PID that a program on the Linux side printed there
printed_pid() { sed -n 's/^pid \([0-9][0-9]*\).*/\1/p' "$1" 2>/dev/null | head -1; }

# ends_soon JOB: whether it ends within 5 seconds
ends_soon() {
    local i
    for ((i = 0; i < 50; i++)); do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.1
    done
    return 1
}

# stop_job JOB FILE SIDE: stop a server or client. One on the Linux side is
# stopped there, by the PID that it prints into FILE: killing wsl.exe alone may
# leave it running.
stop_job() {
    local job=$1 pid= i
    if [ "$3" = linux ]; then
        for ((i = 0; i < 30; i++)); do
            pid=$(printed_pid "$2")
            [ -z "$pid" ] && kill -0 "$job" 2>/dev/null || break
            sleep 0.1
        done
    fi
    if [ -n "$pid" ]; then
        linux kill "$pid" 2>/dev/null
        if ! ends_soon "$job" || linux kill -0 "$pid" 2>/dev/null; then
            linux kill -9 "$pid" 2>/dev/null
        fi
        ends_soon "$job"
    fi
    kill "$job" 2>/dev/null
    wait "$job" 2>/dev/null
}

stop_server() {
    local side=windows
    [ "$mode" != linux-server ] || side=linux
    [ -z "$server" ] || stop_job "$server" "$tmp/server" $side
    server=
}

stop_client() {
    local side=windows
    [ "$mode" != windows-server ] || side=linux
    [ -z "$client" ] || stop_job "$client" "$tmp/client" $side
    client=
}

# Linux sends without delay again.
remove_delay() {
    [ -z "$delayed_dev" ] || linux_admin tc qdisc del dev "$delayed_dev" root 2>/dev/null
    delayed_dev=
}

cleanup() {
    stop_client
    stop_server
    remove_delay
    [ -z "$linux_tmp" ] || linux rm -rf "$linux_tmp"
    [ -z "$tmp" ] || rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

tmp=$(mktemp -d) || exit 2

# ---------------------------------------------------------------- one run

failed=0
pass() { echo "PASS  $mode $name"; }
skip() { echo "SKIP  $mode $name: $*"; }
fail() {
    local log
    echo "FAIL  $mode $name: $*"
    failed=1
    for log in client server; do
        [ ! -s "$tmp/$log" ] || { echo "      --- end of the $log's output"; tail -6 "$tmp/$log" | sed 's/^/      /'; }
    done
}

# start_server [options]: a server for one test, on the side that $mode names
start_server() {
    local try i port_in
    for try in 1 2 3; do
        port_in=$((20000 + (RANDOM * 32768 + RANDOM) % 25000))
        port=$port_in
        : >"$tmp/server"
        if [ "$mode" = linux-server ]; then
            # The shell prints its PID and then becomes iperf3.
            limit=90 linux_exec sh -c 'echo "pid $$"; exec "$@"' sh "$linux_iperf" -s -1 --idle-timeout 30 \
                -B "$linux_address" -p $port --forceflush "$@" >"$tmp/server" 2>&1 &
        else
            "$exe" -s -1 --idle-timeout 30 -B "$windows_address" -p $port --forceflush "$@" \
                >"$tmp/server" 2>&1 &
        fi
        server=$!
        for ((i = 0; i < 150; i++)); do
            if grep -q "Server listening" "$tmp/server"; then
                return 0
            fi
            kill -0 "$server" 2>/dev/null || break
            sleep 0.1
        done
        stop_server
    done
    return 1
}

# run_client [options]: a client on the other side from the server, setting $code
run_client() {
    if [ "$mode" = linux-server ]; then
        ${password+env IPERF3_PASSWORD="$password"} timeout -k 5 20 \
            "$exe" -c "$linux_address" -p $port -f m "$@" >"$tmp/client" 2>&1 &
    else
        linux_exec sh -c 'echo "pid $$"; exec "$@"' sh \
            ${password+env IPERF3_PASSWORD="$password"} timeout -k 5 20 \
            "$linux_iperf" -c "$windows_address" -p $port -f m "$@" >"$tmp/client" 2>&1 &
    fi
    client=$!
    wait "$client"
    code=$?
    client=
}

# The server must end by itself after its one test.
server_ends() {
    local i
    for ((i = 0; i < 100; i++)); do
        kill -0 "$server" 2>/dev/null || break
        sleep 0.1
    done
    ! kill -0 "$server" 2>/dev/null || return 1
    # If it did not end well, stop_server still looks for it on its own side.
    wait "$server" || return 1
    server=
}

# The server's reason for refusing a login, from its debug messages, or nothing
refusal() {
    local n
    n=$(sed -n 's/.*Authentication failed with return code \([0-9][0-9]*\).*/\1/p' "$tmp/server" | head -1)
    case $n in
        '') ;;
        1) echo "return code 1 (the clocks of the two sides differ too much)" ;;
        3) echo "return code 3 (wrong user or password)" ;;
        *) echo "return code $n" ;;
    esac
}

# wrong_figures tcp|udp FILE: what is wrong with the figures in the client's
# report, or nothing. Each direction is taken by itself. Over TCP the receiver
# must count what the sender counted, within a tenth. Over UDP, where every
# stream asks for $udp_rate Mbit/s, at least half of that must arrive and no
# more than half as much again be sent, with less than 20 % lost and less than
# 100 ms of jitter. What the sender has written and the receiver has not read
# when a TCP test ends, up to 16 MiB of buffers on a slow link, may be missing
# besides, but never more than half of what was sent.
# The jitter bound only catches a gross error of unit: loopback shows 0.005 to
# 0.016 ms, and a bound that is safe on a busy computer cannot be tight.
wrong_figures() {
    tr -d '\r' <"$2" | awk -v protocol=$1 -v asked=$udp_rate '
        /^\[ *[0-9]+\].* (sender|receiver) *$/ {
            way = /\[RX-/ ? "the direction to the client" : "the streams"
            end = $NF
            sub(/.* sec +/, "")
            # Bytes, their unit, the rate, its unit, and over UDP the jitter,
            # its unit and lost/total.
            bytes = $1 * ($2 ~ /^K/ ? 1024 : $2 ~ /^M/ ? 1024 ^ 2 : $2 ~ /^G/ ? 1024 ^ 3 : 1)
            n[way, end]++
            total[way, end] += bytes
            rate[way, end] += $3
            ways[way] = 1
            if (protocol == "udp" && end == "receiver") {
                if ($5 >= 100) print "jitter of " $5 " ms"
                split($7, count, "/")
                lost[way] += count[1]
                datagrams[way] += count[2]
            } }
        END {
            for (way in ways) {
                sent = total[way, "sender"]
                got = total[way, "receiver"]
                if (protocol == "tcp") {
                    buffered = sent / 2 < 16 * 1024 ^ 2 ? sent / 2 : 16 * 1024 ^ 2
                    if (got < 0.9 * sent - buffered || got > 1.1 * sent)
                        printf "%s: %.0f bytes sent, %.0f received\n", way, sent, got
                    continue
                }
                if (rate[way, "receiver"] < asked / 2 * n[way, "receiver"])
                    print way ": " rate[way, "receiver"] " of " asked * n[way, "receiver"] " Mbit/s received"
                if (rate[way, "sender"] > asked * 1.5 * n[way, "sender"])
                    print way ": " rate[way, "sender"] " of " asked * n[way, "sender"] " Mbit/s sent"
                if (datagrams[way] == 0 || lost[way] * 5 >= datagrams[way])
                    print way ": " lost[way] + 0 " of " datagrams[way] + 0 " datagrams lost"
            }
        }' | head -1
}

# check RECEIVERS [client options]: one test that must work, in which RECEIVERS
# streams, counting both directions, must receive data, with believable figures
# and none out of order.
# A run whose only fault is datagrams out of order gets up to three tries: a
# network can reorder them, as a receiver without any iperf3 code sees too.
# The server gets $server_options. With retransmits set, Linux must show how
# many the Windows sender counted.
check() {
    local receivers=$1; shift
    local n why try late protocol=tcp
    case " $* " in *" -u "*) protocol=udp ;; esac
    for try in 1 2 3; do
        rm -f "$tmp/client"
        start_server ${server_options[@]+"${server_options[@]}"} || { fail "the server did not start"; return; }
        run_client "$@"
        if [ $code != 0 ]; then
            why=$(refusal)
            fail "client exit code $code${why:+: the server refused the login with $why}"
        elif ! server_ends; then
            fail "the server did not end well"
        else
            n=$(tr -d '\r' <"$tmp/client" | awk '/^\[ *[0-9]+\].* receiver *$/ {
                    sub(/.* sec +/, ""); if ($1 > 0) n++ }
                END { print n + 0 }')
            if [ "$n" != "$receivers" ]; then
                fail "$n of $receivers streams received data"
            elif grep -q "iperf3: error" "$tmp/server"; then
                fail "server: $(grep -m1 "iperf3: error" "$tmp/server" | tr -d '\r')"
            elif [ -n "${retransmits-}" ] && [ "$mode" = windows-server ] &&
                    ! tr -d '\r' <"$tmp/client" | grep -Eq '^\[ *[0-9]+\].*bits/sec +[0-9]+ +sender *$'; then
                fail "no number for retransmits"
            elif why=$(wrong_figures $protocol "$tmp/client") && [ -n "$why" ]; then
                fail "$why"
            elif late=$(grep -h -m1 "out-of-order" "$tmp/client" "$tmp/server" | head -1) &&
                    [ -n "$late" ]; then
                n=$(awk '/datagrams received out-of-order/ { n += $(NF - 3) }
                    END { print n + 0 }' "$tmp/client" "$tmp/server")
                echo "      $mode $name: try $try of 3 rejected, $n datagrams out of order"
                if [ $try != 3 ]; then
                    stop_server
                    continue
                fi
                fail "$late"
            else
                pass
            fi
        fi
        break
    done
    stop_server
}

# ---------------------------------------------------------------- the interface

# linux_dev: the Linux interface that the test uses, in $dev, or in $why the
# reason that its packets cannot be delayed there
linux_dev() {
    why="WSL 1 has no Linux network interface of its own"
    [ -z "$wsl1" ] || return 1
    if [ "$mode" = linux-server ]; then
        dev=$(linux_admin ip -o addr show to "$linux_address" 2>/dev/null | awk '{ print $2; exit }')
    else
        dev=$(linux_admin ip -o route get "$windows_address" 2>/dev/null |
            sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
    fi
    dev=${dev%$'\r'}
    why="Linux does not say which interface the test uses (is ip installed?)"
    [ -n "$dev" ] || return 1
    why="the test uses the loopback interface of Linux; give --linux-address and --windows-address"
    [ "$dev" != lo ] || return 1
}

# ---------------------------------------------------------------- delay
#
# On a path with a long round trip, a sender reaches a high rate only with much
# data on its way: 100 Mbit/s over 100 ms is 1.25 MB. Both sides must let that
# grow by themselves. A Windows iperf3 built with Cygwin could not: its socket
# buffers stopped at 1 MB. Linux holds back what it sends, which is the data in
# one direction and the acknowledgements in the other, so the round trip is the
# same for both.

delay_ms=100
delay_flight=1.5    # MiB that must be on its way; a Linux sender stops near 2.8

# json_number FILE KEY [AFTER]: the first number with this key in iperf3's JSON,
# after the first line that names AFTER
json_number() {
    tr -d '\r' <"$1" | awk -v key="\"$2\":" -v after="${3:+\"$3\"}" '
        after != "" && index($0, after) { after = "" }
        after == "" && $1 == key { printf "%.0f\n", $2 + 0; exit }'
}

# add_delay: have Linux hold back what it sends to the other side for $delay_ms,
# setting $delayed_dev, or $why if it cannot
add_delay() {
    local dev
    linux_dev || return 1
    # The kernel may not load the module by itself.
    linux_admin modprobe sch_netem >/dev/null 2>&1
    # netem drops what does not fit into its queue, which holds 1000 packets
    # unless told otherwise: too few for the 100 ms of a fast sender.
    why=$(linux_admin tc qdisc add dev "$dev" root netem delay "${delay_ms}ms" limit 100000 2>&1) || {
        why="Linux cannot delay packets on $dev (it needs root, tc and netem): $(tr -d '\r' <<<"$why" | head -1)"
        return 1
    }
    delayed_dev=$dev
}

# delayed_run FORWARD [client options]: a TCP test over the delay, in which more
# than $delay_flight MiB must be on its way. In the run with FORWARD set, the
# client sends, so its report has the round-trip time, which must show the
# delay: without it, any rate would pass.
delayed_run() {
    local forward=$1; shift
    local rate rtt why
    rm -f "$tmp/client"
    start_server || { fail "the server did not start"; return; }
    run_client -J -t 8 "$@"
    if [ $code != 0 ]; then
        fail "client exit code $code"
    elif ! server_ends; then
        fail "the server did not end well"
    else
        rate=$(json_number "$tmp/client" bits_per_second sum_received)
        rtt=$(json_number "$tmp/client" mean_rtt)
        [ -z "$forward" ] || delay_seen=
        if [ -n "$forward" ] && [ "${rtt:-0}" -lt $((delay_ms * 900)) ]; then
            fail "the sender's round-trip time is ${rtt:-not there} (in microseconds): no delay of $delay_ms ms"
        elif [ -z "$forward" ] && [ -z "$delay_seen" ]; then
            fail "the run before this one did not show the delay"
        else
            delay_seen=1
            why=$(awk -v rate="${rate:-0}" -v ms=$delay_ms -v need=$delay_flight 'BEGIN {
                flight = rate / 8 * ms / 1000 / 1024 ^ 2
                printf "%.0f Mbit/s received, so %.1f MiB on its way over %d ms", rate / 1e6, flight, ms
                exit flight > need ? 0 : 1 }')
            if [ $? = 0 ]; then
                echo "      $mode $name: $why"
                pass
            else
                fail "$why, not more than $delay_flight"
            fi
        fi
    fi
    stop_server
}

# delayed: TCP over a delayed path, with the client and then the server sending
delayed() {
    local why delay_seen=
    if add_delay; then
        name=tcp-delay;         delayed_run 1
        name=tcp-delay-reverse; delayed_run "" -R
        remove_delay
    else
        for name in tcp-delay tcp-delay-reverse; do
            rm -f "$tmp/client" "$tmp/server"
            skip "$why"
        done
    fi
}

# ---------------------------------------------------------------- logins

# Why the logins cannot be tested, or nothing
no_auth_reason() {
    "$exe" --version | grep -q authentication || { echo "the Windows exe has no OpenSSL"; return; }
    grep -q authentication "$tmp/version" || { echo "the Linux iperf3 has no OpenSSL"; return; }
    command -v openssl >/dev/null || echo "no openssl command to make keys with"
}

# Keys and a user file, on Windows and copied to Linux.
make_credentials() {
    local file
    openssl genrsa -out "$(win_path "$tmp")/private.pem" 2048 2>/dev/null &&
        openssl rsa -in "$(win_path "$tmp")/private.pem" -pubout \
            -out "$(win_path "$tmp")/public.pem" 2>/dev/null || return 1
    printf 'mario,%s\n' "$(printf '{mario}luigi' | sha256sum | cut -d' ' -f1)" >"$tmp/users.csv"
    if [ -z "$linux_tmp" ]; then
        linux_tmp=$(linux mktemp -d /tmp/iperf3-interop.XXXXXX | tr -d '\r') && [ -n "$linux_tmp" ] || return 1
    fi
    for file in private.pem public.pem users.csv; do
        linux tee "$linux_tmp/$file" <"$tmp/$file" >/dev/null || return 1
    done
    credentials=1
}

# no_logins RESULT REASON: report both logins as not run
no_logins() {
    for name in login login-wrong-password; do
        rm -f "$tmp/client" "$tmp/server"
        "$1" "$2"
    done
}

# login: one right and one wrong password
login() {
    local reason server_dir client_dir why
    reason=$(no_auth_reason)
    if [ -n "$reason" ]; then
        if [ -n "$require_auth" ]; then no_logins fail "$reason"; else no_logins skip "$reason"; fi
        return
    fi
    # Both sides have OpenSSL, so this must work.
    [ -n "$credentials" ] || make_credentials ||
        { no_logins fail "could not make the keys or copy them to Linux"; return; }
    if [ "$mode" = linux-server ]; then
        server_dir=$linux_tmp client_dir=$(win_path "$tmp")
    else
        server_dir=$(win_path "$tmp") client_dir=$linux_tmp
    fi
    # --debug=1 makes the server say why it refuses a login.
    local server_options=(--rsa-private-key-path="$server_dir/private.pem"
        --authorized-users-path="$server_dir/users.csv" --debug=1)
    local user=(--username=mario --rsa-public-key-path="$client_dir/public.pem" -t 1)
    local password

    name=login
    password=luigi
    check 1 "${user[@]}"

    name=login-wrong-password
    password=wrong
    rm -f "$tmp/client"
    if start_server "${server_options[@]}"; then
        run_client "${user[@]}"
        why=$(refusal)
        # A server that crashes hangs up too, so ask the server, not the client.
        if [ $code = 0 ]; then
            fail "a wrong password was accepted"
        elif [ $code = 124 ]; then
            fail "the client did not end"
        elif [[ $why != "return code 3 "* ]]; then
            fail "client exit code $code, and the server ${why:+refused the login with }${why:-did not say that it refused the login}"
        elif ! server_ends; then
            fail "the server did not end well"
        else
            pass
        fi
    else
        fail "the server did not start"
    fi
    stop_server
}

# ---------------------------------------------------------------- runs

mode=setup
# The first call may have to start WSL, so it gets longer.
limit=120 linux "$linux_iperf" --version >"$tmp/version" 2>&1
code=$?
[ $code != 124 ] || stop "cannot run the Linux iperf3: no answer before the 120 s timeout"
[ $code = 0 ] && grep -q "^iperf " "$tmp/version" ||
    stop "cannot run the Linux iperf3: $(tr -d '\0' <"$tmp/version" | head -3)"

# A Linux server makes a socket for each UDP stream, all on one port, and Linux
# gives a datagram to the socket that is connected to its sender. WSL 1 runs
# Linux programs on the network code of Windows, which does not do that, so we
# take it that this is why only the first stream of a server in WSL 1 gets data
# and a client with several streams waits until its time limit. (The server of
# iperf3.exe shares one socket.) The GitHub job shows the same with a Linux
# client. WSL 1 names its kernel like "4.4.0-26100-Microsoft", WSL 2 like
# "6.6.87.2-microsoft-standard-WSL2".
wsl1_kernel() { grep -q '^Linux [^ ]* [0-9.]*-[0-9]*-Microsoft ' "$1"; }
wsl1=
! wsl1_kernel "$tmp/version" || wsl1=1
# check, for a run with several UDP streams.
several_udp() {
    if [ "$mode" = linux-server ] && [ -n "$wsl1" ]; then
        skip "a Linux server in WSL 1 cannot take several UDP streams"
    else
        check "$@"
    fi
}

udp_rate=20     # Mbit/s, for each UDP stream
for mode in $modes; do
    name=tcp;                   check 1 -t 2
    name=tcp-reverse;           retransmits=1 check 1 -R -t 2
    name=tcp-bidir;             check 2 --bidir -t 2
    name=tcp-parallel;          check 4 -P 4 -t 2
    name=udp;                   check 1 -u -b ${udp_rate}M -t 2
    name=udp-parallel;          several_udp 4 -u -b ${udp_rate}M -P 4 -t 2
    name=udp-parallel-reverse;  several_udp 4 -u -b ${udp_rate}M -P 4 -R -t 2
    name=udp-bidir;             several_udp 4 -u -b ${udp_rate}M --bidir -P 2 -t 2
    delayed
    login
done

exit $failed
