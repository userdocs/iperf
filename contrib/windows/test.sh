#!/bin/bash
# Loopback tests for a native Windows iperf3.exe.
#
# Usage: contrib/windows/test.sh [path-to-exe] [case ...]
#
# If OLD_CLIENT names another iperf3 exe, the cases with several UDP streams use
# it as their client, to show that older clients work with this server.
#
# Without case names every case runs, but planted_dll only where CI is set.
#
# A case that has not ended after CASE_LIMIT seconds (180 if not set) is stopped
# and fails.
#
# Every case starts its own server and prints PASS, FAIL or SKIP. The exit code is 1 if
# any case failed. Limits are generous so that a busy computer does not fail a
# case; they are there to catch hangs.

# Relative paths are the caller's, so note where that is before moving.
start=$PWD
cd "$(dirname "$0")/../.." || exit 1
exe=$PWD/dist/windows-x86_64/iperf3.exe
# from_start FILE: the same file, whatever the current folder is
from_start() { case $1 in /* | ?:*) echo "$1" ;; *) echo "$start/$1" ;; esac; }
case ${1-} in *.exe) exe=$(from_start "$1"); shift ;; esac
[ -x "$exe" ] || { echo "test.sh: $exe not found; run contrib/windows/build.sh first" >&2; exit 1; }
# windows_exe: the exe's path as Windows writes it, for Windows programs that get
# it as an argument: objdump, nm, addr2line and $breaker. MSYS2 does not translate
# a path with a ; in it, as that of a source in a folder named "a;b".
windows_exe() { cygpath -m "$exe"; }
old_client=$(from_start "${OLD_CLIENT:-$exe}")
[ -x "$old_client" ] || { echo "test.sh: OLD_CLIENT $old_client not found" >&2; exit 1; }

# build.sh puts the helper in its build folder. After build.sh --build-dir DIR,
# set BREAKER=DIR/src/t_win32_break.exe.
. contrib/windows/build-dir.sh
breaker=$(from_start "${BREAKER:-$(default_build_dir "$PWD")/src/t_win32_break.exe}")

jobs_at_once=4
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
# Nothing is ever written to it: a read from it with a time limit is a pause
# that starts no program.
mkfifo "$tmp/tick" || exit 1
exec {tick}<>"$tmp/tick"

# ---------------------------------------------------------------- helpers
# Each case runs in its own subshell, with its own $dir, $port and $server.

die() { echo "$*"; exit 1; }
skip() { echo "$*"; exit 77; }

# start_server [options]: start a server on a free port and wait until it listens.
# server_exe=FILE and server_out=FILE before it start another copy of iperf3;
# server_log=FILE is the --logfile among the options.
start_server() {
    local try i out=${server_out:-$dir/server}
    for try in 1 2 3 4 5; do
        port=$((20000 + (RANDOM * 32768 + RANDOM) % 25000))
        # Or the output of a server started before may be read as this one's.
        rm -f "$out"
        "${server_exe:-$exe}" -s -p $port --forceflush "$@" >"$out" 2>&1 &
        server=$!
        for ((i = 0; i < 150; i++)); do
            grep -qs "Server listening" "${server_log:-$out}" && return
            kill -0 $server 2>/dev/null || break
            sleep 0.1
        done
        kill $server 2>/dev/null
        wait $server 2>/dev/null
    done
    die "server did not start: $(tail -3 "$out")"
}

# The limit that a case gives client or text_client only has to end a hang, and
# the start of the program alone can take 15 s on a busy computer.
hang_limit() { limit=$(($1 > 45 ? $1 : 45)); }

# wait_for_text LIMIT TEXT FILE PID: wait until the file has the text, or the
# process has ended, or for LIMIT seconds
wait_for_text() {
    local end=$((SECONDS + $1))
    while ! grep -qs "$2" "$3" && kill -0 $4 2>/dev/null && ((SECONDS < end)); do
        sleep 0.1
    done
}

# client LIMIT [options]: run a client with JSON output, setting $code
client() {
    local limit; hang_limit $1; shift
    timeout "$limit" "$exe" -c 127.0.0.1 -p $port -J "$@" >"$dir/json" 2>"$dir/error"
    code=$?
    [ $code != 124 ] || die "client still running after $limit s: $*"
}

# child_winpid JOB: the Windows process ID of what this `timeout` job runs
child_winpid() { ps -l | sed 's/^[A-Z]/ /' | awk -v job=$1 '$2 == job { print $4; exit }'; }

# hung_state JOB: what the program that this `timeout` job runs is doing. It only
# reads: MSYS's ps finds the program, and PowerShell is part of Windows.
hung_state() {
    local pid
    pid=$(child_winpid $1)
    if [ -z "$pid" ]; then
        echo "only timeout is left, the program has ended"
        return
    fi
    windows_state $pid
}

# windows_state WINPID: what Windows says that process is doing, and which
# processes it has started: MSYS's ps does not list one that is still starting.
windows_state() {
    # PowerShell may not start either if nothing does, so it has a limit too,
    # shorter than the backstop of limited.
    { HUNG_PID=$1 timeout -k 5 40 env -u PSModulePath \
        "$SYSTEMROOT/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -Command '
        $p = Get-Process -Id $env:HUNG_PID -ErrorAction Stop
        "process $($p.Id) $($p.ProcessName): $($p.TotalProcessorTime.TotalSeconds) s of CPU time"
        foreach ($t in $p.Threads) {
            $why = if ($t.ThreadState -eq "Wait") { $t.WaitReason }
            "thread $($t.Id): $($t.ThreadState) $why"
        }
        foreach ($c in Get-CimInstance Win32_Process -Filter "ParentProcessId = $($p.Id)" -ErrorAction SilentlyContinue) {
            "started by it: $($c.ProcessId) $($c.Name) at $($c.CreationDate)"
        }
        "modules: $($p.Modules.ModuleName -join [char]32)"' 2>&1
        local code=$?
        case $code in
            0) ;;
            124 | 137) echo "no state: PowerShell did not answer (exit code $code)" ;;
            *) echo "no state: PowerShell failed (exit code $code)" ;;
        esac; } | tr -d '\r'
}

# limited SECONDS FILE PROGRAM [args]: run it as `timeout` does, with its output
# in FILE and nothing to read, and set $code. When the time is up, say what the
# program is doing before stopping it, and end the case.
limited() {
    local limit=$1 out=$2 job end state; shift 2
    # timeout's own limit only ends the program if this shell does not.
    timeout -k 5 $((limit + 60)) "$@" >"$out" 2>&1 </dev/null &
    job=$!
    end=$((SECONDS + limit))
    while kill -0 $job 2>/dev/null; do
        if [ $SECONDS -gt $end ]; then
            state=$(hung_state $job)
            kill $job 2>/dev/null
            wait $job 2>/dev/null
            die "still running after $limit s
$state
it had printed: $(tail -c 2000 "$out")"
        fi
        sleep 0.1
    done
    wait $job
    code=$?
}

# The server must finish by itself after one test (-1).
server_exits_ok() {
    # The server waits up to 10 s for its client to close the connection.
    local end=$((SECONDS + 30))
    while kill -0 $server 2>/dev/null && ((SECONDS < end)); do sleep 0.1; done
    if kill -0 $server 2>/dev/null; then
        kill $server
        die "server still running after the test"
    fi
    wait $server || die "server exit code $?: $(tail -3 "$dir/server")"
}

# value SECTION KEY: a number from a summary section of the client's JSON
value() {
    awk -v section="\"$1\":" -v key="\"$2\":" '
        $1 == section { inside = 1 }
        inside && $1 == key { sub(/,$/, "", $2); printf "%.0f\n", $2; exit }' "$dir/json"
}

# json_number KEY: the first number with this name in the client's JSON
json_number() {
    awk -v key="\"$1\":" '$1 == key { sub(/,$/, "", $2); print $2; exit }' "$dir/json"
}

received() {
    local n; n=$(value "${1:-sum_received}" bytes)
    [ "${n:-0}" -gt 0 ] || die "no bytes in ${1:-sum_received}"
}

# sums: what the last test moved each way by the client's JSON, for the message
# of a failure. A sender that never ran and data lost on its way look the same
# without it.
sums() {
    echo "sum_sent $(value sum_sent bytes) bytes in $(test_ms sum_sent) ms," \
        "sum_received $(value sum_received bytes) in $(test_ms sum_received) ms;" \
        "the other way: sent $(value sum_sent_bidir_reverse bytes)," \
        "received $(value sum_received_bidir_reverse bytes)"
}

# test_ms [SECTION]: how long the test itself took, from the receiver's figures
test_ms() {
    awk -v section="\"${1:-sum_received}\":" '$1 == section { inside = 1 }
        inside && $1 == "\"seconds\":" { printf "%.0f\n", $2 * 1000; exit }' "$dir/json"
}

# on_time SECONDS LIMIT: many busy streams must not keep the main thread from
# ending the test.
on_time() {
    local ms; ms=$(test_ms)
    [ "${ms:-0}" -ge $(($1 * 900)) ] && [ "$ms" -le $(($2 * 1000)) ] ||
        die "a $1 s test took ${ms:-unknown} ms"
}

# most_arrived: at least half of the 50 Mbit/s that the UDP cases ask for, no
# more than a tenth above it sent, and believable figures for jitter and loss
most_arrived() {
    local r; r=$(value sum_received bits_per_second)
    [ "${r:-0}" -ge 25000000 ] || die "asked for 50 Mbit/s, received $r bit/s"
    r=$(value sum_sent bits_per_second)
    [ "${r:-0}" -le 55000000 ] || die "asked for 50 Mbit/s, sent $r bit/s"
    # jitter_ms is in milliseconds, and no two datagrams take quite as long.
    # + 0, or awk compares what sub has left as text: "5.3" is then above 100.
    # The loss is a share of the datagrams sent, a few of which the receiver
    # may not have counted. The jitter bound only catches a gross error of unit:
    # loopback shows 0.005 to 0.016 ms, and a bound that is safe on a busy
    # computer cannot be tight.
    r=$(awk '$1 == "\"sum_sent\":" { side = "sent" }
        $1 == "\"sum_received\":" { side = "received" }
        side && /"(jitter_ms|lost_packets|packets|lost_percent)":/ { sub(/,$/, "", $2); v[side, $1] = $2 + 0 }
        side && /}/ { if (side == "received") exit; side = "" }
        END { j = v["received", "\"jitter_ms\":"]; l = v["received", "\"lost_packets\":"]
            n = v["sent", "\"packets\":"]; p = v["received", "\"lost_percent\":"]; d = n > 0 ? p - 100 * l / n : 1
            if (!(j > 0 && j < 100 && p < 50 && d < 0.1 && d > -0.1))
                print "jitter " j " ms, lost " l " of " n ", " p " %" }' "$dir/json")
    [ -z "$r" ] || die "$r"
}

# reversed: the client of the last test was told to receive, and did
reversed() {
    [ "$(json_number reverse) $(json_number sender)" = "1 false" ] ||
        die "-R: reverse is $(json_number reverse), the client's stream sends: $(json_number sender)"
}

# simple LIMIT [client options]: one test that must work and move data
simple() {
    start_server -1
    client "$@"
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
    received
    server_exits_ok
}

# text_client LIMIT [options]: run $client_exe with text output, setting $code
text_client() {
    local limit; hang_limit $1; shift
    timeout "$limit" "${client_exe:-$exe}" -c 127.0.0.1 -p $port -f m "$@" >"$dir/out" 2>&1
    code=$?
    [ $code != 124 ] || die "client still running after $limit s"
}

# streams_with_bytes: the streams that the client's report shows as received
streams_with_bytes() {
    awk '/^\[ *[0-9]+\].* receiver *$/ { sub(/.* sec +/, ""); if ($1 > 0) n++ }
        END { print n + 0 }' "$dir/out"
}

# wait_lines COUNT PATTERN: wait until the server's log has that many such lines.
# The server flushes its log with each report, not with each line.
wait_lines() {
    local i
    for ((i = 0; i < 300; i++)); do
        [ "$(grep -c "$2" "${server_log:-$dir/server}")" -lt "$1" ] || return 0
        sleep 0.1
    done
    die "the server's log has no $1 lines with '$2': $(tail -3 "$dir/server")"
}

# listens: how often the server has said that it listens. Count before a test,
# then server_is_idle COUNT waits until it has finished that test.
listens() { grep -c "Server listening" "${server_log:-$dir/server}"; }
server_is_idle() { wait_lines $(($1 + 1)) "Server listening"; }

# udp_test STREAMS [client options]: one UDP test on the running server. Every
# stream, counting both directions, must receive data in order, over the
# server's own port, at least half of the rate asked for with -b 20M, and be
# sent no more than a tenth above it.
udp_test() {
    local streams=$1; shift
    local from connected slow idle
    from=$(($(wc -l <"$dir/server") + 1))
    idle=$(listens)
    text_client 20 -u -b 20M "$@"
    client_done=$EPOCHREALTIME
    [ $code = 0 ] || die "'$*': exit code $code: $(grep -i error "$dir/out" | head -3)"
    server_is_idle $idle
    [ "$(streams_with_bytes)" = "$streams" ] ||
        die "'$*': $(streams_with_bytes) of $streams streams received data"
    # The rate is summed for each direction, which --bidir labels.
    slow=$(awk '/^\[ *[0-9]+\].* receiver *$/ {
            way = /\[RX-/ ? "RX" : "TX"
            sub(/.* sec +/, ""); rate[way] += $3; n[way]++ }
        END { for (way in n) if (rate[way] < 10 * n[way]) print rate[way] " of " 20 * n[way] " Mbit/s" }' "$dir/out")
    [ -z "$slow" ] || die "'$*': received $slow"
    local fast
    fast=$(awk '/^\[ *[0-9]+\].* sender *$/ {
            way = /\[RX-/ ? "RX" : "TX"
            sub(/.* sec +/, ""); rate[way] += $3; n[way]++ }
        END { for (way in n) if (rate[way] > 22 * n[way]) print rate[way] " of " 20 * n[way] " Mbit/s" }' "$dir/out")
    [ -z "$fast" ] || die "'$*': sent $fast"
    ! grep -q "out-of-order" "$dir/out" || die "'$*': $(grep -m1 "out-of-order" "$dir/out")"
    ! tail -n +$from "$dir/server" | grep -q "out-of-order" ||
        die "'$*': server: $(grep "out-of-order" "$dir/server" | tail -1)"
    connected=$(tail -n +$from "$dir/server" | grep -c " connected to ")
    [ "$connected" = "$streams" ] || die "'$*': the server set up $connected streams, not $streams"
    connected=$(tail -n +$from "$dir/server" | grep -c " port $port connected to ")
    [ "$connected" = "$streams" ] || die "'$*': $connected of $streams streams use port $port"
}

# strays: 20 datagrams of 100 bytes to the server's UDP port, from a sender
# that has no stream. An argument is the pause between them, in seconds.
strays() {
    local s i nap
    # read waits on a pipe that never has data: starting a sleep for each pause
    # takes far longer than the pause.
    [ -p "$dir/nap" ] || mkfifo "$dir/nap"
    exec {nap}<>"$dir/nap"
    exec {s}<>/dev/udp/127.0.0.1/$port || die "cannot send to port $port"
    for ((i = 0; i < 20; i++)); do
        printf '%100s' '' >&$s
        [ -z "${1-}" ] || read -r -t $1 -u $nap _
    done
    exec {s}>&-
}

# byte FD [SECONDS]: read one byte and set $byte to its number. It starts no
# process: a busy computer can take seconds to start one, and the server counts
# them against its limit for a test's setup.
byte() {
    local c LC_ALL=C
    byte=
    IFS= read -r -d '' -n 1 -t ${2-10} -u $1 c || return
    printf -v byte %d "'$c"
}

# ask_server JSON: connect and send these parameters, as a client does. Sets
# $ctrl to the connection and $states to the two states the server sent.
ask_server() {
    local end=$((SECONDS + 45)) length byte
    # A server that writes JSON does not say when it listens: try until it does.
    until { exec {ctrl}<>/dev/tcp/127.0.0.1/$port; } 2>/dev/null; do
        ((SECONDS < end)) || die "cannot connect"
        sleep 0.1
    done
    printf '%-36s\0' half-a-client >&$ctrl                       # the cookie
    byte $ctrl; states=$byte                                     # PARAM_EXCHANGE
    printf -v length %02x ${#1}
    printf "\\0\\0\\0\\x$length" >&$ctrl
    printf %s "$1" >&$ctrl
    byte $ctrl; states+=" $byte"                                 # CREATE_STREAMS
}

# A real client cannot be stopped between two of its streams, so this speaks
# just enough of the protocol: half_a_client ASKED OPENED [before [MORE]] asks
# for ASKED UDP streams and opens OPENED of them, running the command `before`
# ahead of each. MORE is more parameters, such as '"reverse":true,'. Then it
# creates $dir/half, with the states the server sent, and waits to be killed.
half_a_client() {
    local ctrl udp i states byte
    ask_server '{"udp":true,'${4-}'"time":10,"parallel":'$1',"len":1000,"bandwidth":1000000}'
    for ((i = 0; i < $2; i++)); do
        ${3-}
        exec {udp}<>/dev/udp/127.0.0.1/$port
        printf 6789 >&$udp                                       # UDP_CONNECT_MSG
        byte $udp || die "no reply for stream $i"               # UDP_CONNECT_REPLY
    done
    # With all streams open the test starts: TEST_START and TEST_RUNNING.
    for ((i = 0; $2 == $1 && i < 2; i++)); do
        byte $ctrl; states+=" $byte"
    done
    echo $states >"$dir/half"
    read -r -t 60 _ <&$ctrl
}

# silent_client PARAMETERS: ask for a test, open no stream and wait to be killed
silent_client() {
    local ctrl states
    ask_server "$1"
    echo $states >"$dir/half"
    read -r -t 60 _ <&$ctrl
}

# start_half_a_client ASKED OPENED [before]: run it, setting $half to its PID,
# and wait until its streams are open
start_half_a_client() { start_partway half_a_client "$@"; }

# start_partway COMMAND...: run a client that stops partway, setting $half to its
# PID, and wait until it has got as far as it goes
start_partway() {
    local i
    rm -f "$dir/half"
    "$@" >"$dir/half_error" 2>&1 &
    half=$!
    for ((i = 0; i < 300; i++)); do
        [ ! -s "$dir/half" ] || return 0
        kill -0 $half 2>/dev/null || break
        sleep 0.1
    done
    [ ! -s "$dir/half" ] || return 0            # it got there, then ended
    die "half a client did not get its streams: $(cat "$dir/half_error") $(tail -3 "$dir/server")"
}

# ------------------------------------------------------------------ cases

case_tcp()         { simple 15 -t 2; }
case_tcp6()        { simple 15 -6 -c ::1 -t 2; }
case_tcp_reverse() { simple 15 -R -t 2; reversed; }
case_tcp_bidir()   { simple 15 --bidir -t 2; received sum_received_bidir_reverse; }
case_tcp_options() {
    simple 15 -N -w 256K -t 2
    local n; n="$(json_number sndbuf_actual) $(json_number rcvbuf_actual)"
    [ "$n" = "262144 262144" ] || die "-w 256K: send and receive buffers of $n"
}
case_udp()         { simple 15 -u -b 50M -t 2; most_arrived; }
case_udp6()        { simple 15 -6 -c ::1 -u -b 50M -t 2; most_arrived; }
case_udp_reverse() { simple 15 -u -R -b 50M -t 2; reversed; most_arrived; }
case_slow_rate()   { simple 15 -b 1K -t 2; }
case_blocks()      { simple 30 -k 100; }

# The sender reports what Windows knows about its connections, also to a client
# that receives.
case_tcp_stats() {
    start_server
    client 15 -t 2
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    local key
    for key in retransmits snd_cwnd snd_wnd rtt pmtu max_rtt min_rtt mean_rtt; do
        grep -q "\"$key\":" "$dir/json" || die "no \"$key\" in the JSON"
    done
    [[ $(value sum_sent retransmits) =~ ^[0-9]+$ ]] || die "no retransmit total"
    ! grep -Eq '"(rtt|snd_cwnd|pmtu)":[[:space:]]*-' "$dir/json" || die "negative rtt, snd_cwnd or pmtu"

    local options
    for options in "-R -t 1" "-O 1 -t 1"; do
        client 15 $options
        [ $code = 0 ] || die "'$options': $(grep '"error"' "$dir/json")"
        [[ $(value sum_sent retransmits) =~ ^[0-9]+$ ]] || die "'$options': no retransmit total"
    done

    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 >"$dir/out" 2>&1 || die "text output: $(tail -3 "$dir/out")"
    grep -q "Retr.*Cwnd" "$dir/out" || die "no Retr and Cwnd heading"
    kill $server
}

# congestion SIDE: the algorithm in the JSON of the last test
congestion() {
    sed -n "s/.*\"$1_tcp_congestion\":[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$dir/json"
}

# -C sets the algorithm at both ends, and only for that test.
case_congestion() {
    start_server -B 127.0.0.1
    local options usual idle
    # -N makes the server open a new listener for the streams.
    for options in "" "-R" "-N" "--bidir" "-P 2"; do
        client 15 -t 1 $options
        [ $code = 0 ] || die "'$options': $(grep '"error"' "$dir/json")"
        usual=$(congestion receiver)
        [ -n "$(congestion sender)" ] && [ -n "$usual" ] && [ "$usual" != reno ] ||
            die "'$options': algorithms '$(congestion sender)' and '$usual'"
        client 15 -t 1 -C reno $options
        [ $code = 0 ] || die "'-C reno $options': $(grep '"error"' "$dir/json")"
        [ "$(congestion sender) $(congestion receiver)" = "reno reno" ] ||
            die "'-C reno $options': '$(congestion sender)' and '$(congestion receiver)'"
        client 15 -t 1 $options
        [ $code = 0 ] || die "'$options' after -C: $(grep '"error"' "$dir/json")"
        [ "$(congestion sender) $(congestion receiver)" = "$usual $usual" ] ||
            die "'$options' after -C reno: '$(congestion sender)' and '$(congestion receiver)'"
    done

    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 -C newreno --debug >"$dir/out" 2>&1 ||
        die "-C newreno: $(tail -3 "$dir/out")"
    sed -n '/^send_parameters:/,/^}/p' "$dir/out" | grep -q '"congestion":[[:space:]]*"reno"' ||
        die "newreno was not sent as reno: $(grep '"congestion' "$dir/out")"

    idle=$(listens)
    client 15 -t 1 -C nonsense
    [ $code != 0 ] && [ $code != 124 ] || die "-C nonsense: exit code $code"
    grep -q '"error":.*congestion' "$dir/json" || die "-C nonsense: $(grep '"error"' "$dir/json")"
    server_is_idle $idle
    client 15 -t 1
    [ $code = 0 ] || die "after -C nonsense: $(grep '"error"' "$dir/json")"
    unknown_to_server
    client 15 -t 1
    [ $code = 0 ] || die "after a name the server does not know: $(grep '"error"' "$dir/json")"
    kill $server
}

# The Windows client stops at a name it does not know, so this speaks enough of
# the protocol to send one to the server, which warns once and starts the test.
unknown_to_server() {
    local from idle states warnings
    from=$(($(wc -l <"$dir/server") + 1))
    idle=$(listens)
    states=$(
        exec {ctrl}<>/dev/tcp/127.0.0.1/$port || die "cannot connect"
        printf '%-36s\0' unknown-congestion >&$ctrl              # the cookie
        timeout 10 head -c 1 <&$ctrl | od -An -tu1              # PARAM_EXCHANGE
        json='{"tcp":true,"time":10,"parallel":1,"len":1000,"congestion":"nonsense"}'
        printf "\\0\\0\\0\\x$(printf %02x ${#json})" >&$ctrl
        printf %s "$json" >&$ctrl
        timeout 10 head -c 1 <&$ctrl | od -An -tu1              # CREATE_STREAMS
        exec {data}<>/dev/tcp/127.0.0.1/$port || die "cannot connect the stream"
        printf '%-36s\0' unknown-congestion >&$data
        timeout 10 head -c 2 <&$ctrl | od -An -tu1)             # TEST_START, TEST_RUNNING
    [ "$(echo $states)" = "9 10 1 2" ] ||
        die "unknown name: the server sent '$(echo $states)': $(tail -3 "$dir/server")"
    server_is_idle $idle
    warnings=$(tail -n +$from "$dir/server" | grep -c "warning: TCP congestion")
    [ "$warnings" = 1 ] || die "unknown name: $warnings warnings, not 1"
}

case_snd_timeout()  { simple 15 --snd-timeout 5000 -t 1; }

# winpid JOB: the Windows process ID of a program that this shell started
winpid() { ps -l | sed 's/^[A-Z]/ /' | awk -v job=$1 '$1 == job { print $4; exit }'; }

# affinity_masks PID...: the CPUs that each of these Windows processes may use
affinity_masks() {
    local ids=$(IFS=,; echo "$*")
    echo $(timeout 60 env -u PSModulePath "$SYSTEMROOT/System32/WindowsPowerShell/v1.0/powershell.exe" \
        -NoProfile -Command "foreach (\$id in $ids) { (Get-Process -Id \$id).ProcessorAffinity.ToInt64() }" 2>&1 | tr -d '\r')
}

# -A n,m binds the client to CPU n and, for that test, the server to CPU m. After
# the test iperf3 gives the server all CPUs again (iperf_clearaffinity()), not
# the mask it was started with, so it may use every CPU it could use before, and
# more if it was started on fewer.
case_affinity() {
    local cpu=1 server_pid usual masks client_job idle try late
    [ "$(nproc)" -gt 1 ] || cpu=0
    timeout 60 env -u PSModulePath "$SYSTEMROOT/System32/WindowsPowerShell/v1.0/powershell.exe" \
        -NoProfile -Command 'exit 0' >"$dir/out" 2>&1 </dev/null ||
        skip "PowerShell cannot be started (exit code $?)"
    start_server -B 127.0.0.1
    server_pid=$(winpid $server)
    usual=$(affinity_masks $server_pid)
    # Without a mask to compare with, any mask would pass the check after the test.
    [[ $usual =~ ^-?[0-9]+$ && $usual != 0 ]] ||
        skip "PowerShell gave no CPU mask for the server: '$usual'"
    # The masks can only be read while the client runs, and PowerShell can take
    # longer to start than that: try twice. The rate does not matter to the masks,
    # so leave the CPUs to the other cases.
    for try in 1 2; do
        idle=$(listens)
        timeout -k 5 90 "$exe" -c 127.0.0.1 -p $port -A $cpu,0 -t 25 -b 10M --forceflush >"$dir/out" 2>&1 &
        client_job=$!
        wait_for_text 45 " sec " "$dir/out" $client_job
        masks=$(affinity_masks $(child_winpid $client_job) $server_pid)
        late=
        if [ "$masks" != "$((1 << cpu)) 1" ]; then
            ! kill -0 $client_job 2>/dev/null ||
                die "-A $cpu,0: the client and server run on CPU masks '$masks': $(tail -3 "$dir/out")"
            late=yes
        fi
        wait $client_job || die "-A $cpu,0: client exit code $?: $(tail -3 "$dir/out")"
        server_is_idle $idle
        [ -n "$late" ] || break
        [ $try = 1 ] || skip "PowerShell answered too late"
    done
    masks=$(affinity_masks $server_pid)
    [[ $masks =~ ^-?[0-9]+$ ]] && (((masks & usual) == usual)) ||
        die "after the test the server's CPU mask is $masks, which lacks CPUs of $usual"
    timeout 45 "$exe" -c 127.0.0.1 -p $port -A 999 >"$dir/out" 2>&1
    [ $? = 1 ] && grep -qi "affinity: invalid argument" "$dir/out" || die "CPU 999: $(cat "$dir/out")"
}

case_bytes() {
    simple 30 -n 5M
    [ "$(value sum_sent bytes)" -ge 5242880 ] || die "sent fewer than 5 MiB"
    # The server does not count the data still on the way when the test ends.
    [ "$(value sum_received bytes)" -ge $((5242880 - 131072)) ] ||
        die "the server received more than one block less than 5 MiB"
}

# A test limited by -n or -k ends when the amount is there, also without interval
# reports, and reports how long that took, not the time until the next report.
# Every test here needs less than 0.6 s.
case_limit_ends() {
    start_server -B 127.0.0.1
    local options interval side ms bytes amount
    local udp="-u -b 100M -l 1000"
    for options in "-n 5M" "-k 40" "-n 5M -R" "-k 40 -R" "-n 5M --bidir" "-n 5M -O 1" "-k 2 -b 8M" \
        "$udp -n 1M" "$udp -k 1000" "$udp -n 1M -R" "$udp -k 1000 -R"; do
        case $options in
            "-k 2 "*) amount=$((2 * 131072)) ;;
            *"-k 40"*) amount=$((40 * 131072)) ;;
            *"-k 1000"*) amount=1000000 ;;
            *"-n 1M"*) amount=1048576 ;;
            *"-n 5M"*) amount=5242880 ;;
            *) die "no amount is known for '$options'" ;;
        esac
        for interval in "-i 5" "-i 0"; do
            client 15 $options $interval
            [ $code = 0 ] || die "'$options $interval': $(grep '"error"' "$dir/json")"
            # With -O the server's omitted part can end after the client's,
            # and then it omits what this short test sent.
            bytes=$(value sum_received bytes)
            [[ $options = *-O* ]] || [ "${bytes:-0}" -gt 0 ] ||
                die "'$options $interval': nothing was received ($(sums))"
            # The client's own side must have got to the amount; with --bidir
            # either direction ends the test. Not with -O, as above.
            case $options in
                *-O*) bytes=$amount ;;
                *--bidir*)
                    bytes=$(value sum_sent bytes)
                    [ "${bytes:-0}" -ge $amount ] || bytes=$(value sum_received_bidir_reverse bytes) ;;
                *-R*) bytes=$(value sum_received bytes) ;;
                *) bytes=$(value sum_sent bytes) ;;
            esac
            [ "${bytes:-0}" -ge $amount ] ||
                die "'$options $interval': ended after ${bytes:-0} of $amount bytes ($(sums))"
            for side in sum_sent sum_received; do
                ms=$(test_ms $side)
                [ "${ms:-9999}" -lt 900 ] || die "'$options $interval': $side took ${ms:-unknown} ms"
            done
        done
    done
    kill $server
}

case_tcp_128() {
    simple 40 -P 128 -t 3
    local n; n=$(grep -o '"socket":[[:space:]]*[0-9]*' "$dir/json" | sort -u | wc -l)
    [ "$n" = 128 ] || die "expected 128 streams, saw $n"
    on_time 3 6
}

case_bidir_64() {
    # Only the time: with both ends on one computer, hundreds of busy threads
    # share the CPUs, and Windows can leave one direction waiting for seconds.
    simple 40 -P 64 --bidir -t 3
    on_time 3 6
}

# Many paced streams must all stop when the amount has been sent. They would
# otherwise go on sending while they are stopped one by one.
case_bytes_paced() {
    simple 30 -P 64 -b 2M -n 40M
    local n sent; n=$(value sum_received bytes); sent=$(value sum_sent bytes)
    # Each half second sends 8 MiB. Stopped one by one, they send 65 MiB or more.
    [ "$sent" -ge 41943040 ] && [ "$sent" -le 60000000 ] || die "asked for 40 MiB, sent $sent bytes"
    # The test ends when the last blocks are sent, and the server does not count
    # what it reads after that: at most the last 128 KiB block of each stream.
    [ "$n" -ge $((sent - 64 * 131072)) ] && [ "$n" -le "$sent" ] || die "sent $sent bytes, received $n"
}

# The segment size is only visible in the program's own report of the option, so
# t_win32 checks the size itself.
case_mss() {
    start_server
    local options
    for options in "-M 1000" "-M 1000 -R" "-6 -c ::1 -M 1300" "-6 -c ::1 -M 1300 -R"; do
        client 15 -t 1 $options
        [ $code = 0 ] || die "'$options': $(grep '"error"' "$dir/json")"
        received
    done
    # Windows cannot do this, and must not say that it did.
    for options in "-M 1000" "-M 1219 -R"; do
        client 15 -t 1 -6 -c ::1 $options
        [ $code != 0 ] || die "'$options' was accepted over IPv6"
        grep -q "unable to set TCP/SCTP MSS" "$dir/json" || die "'$options': unclear error: $(grep '"error"' "$dir/json")"
    done
}

case_rate() {
    simple 20 -b 20M -t 5
    local r; r=$(value sum_received bits_per_second)
    [ "$r" -ge 18000000 ] && [ "$r" -le 22000000 ] || die "asked for 20 Mbit/s, got $r bit/s"
}

# The same server must serve several clients, one after the other.
case_repeat() {
    start_server
    local options
    for options in "-t 1" "-u -b 10M -t 1" "-R -t 1" "-u -b 10M -t 1"; do
        client 15 $options
        [ $code = 0 ] || die "'$options': exit code $code: $(grep '"error"' "$dir/json")"
        received
    done
    kill $server
}

# Several UDP streams on one server, which share its socket there.
case_udp_multi() {
    client_exe=$old_client
    local address
    for address in 127.0.0.1 "::1"; do
        start_server -B $address
        local to=
        [ $address = 127.0.0.1 ] || to="-6 -c $address"
        udp_test 4 $to -t 2 -P 4
        udp_test 4 $to -t 2 -P 4 -R
        udp_test 2 $to -t 2 --bidir
        udp_test 4 $to -t 2 --bidir -P 2
        kill $server
    done
}

case_udp_128() {
    client_exe=$old_client
    start_server -B 127.0.0.1
    local try n
    for try in 1 2 3; do
        text_client 40 -u -P 128 -b 1M -t 3
        [ $code = 0 ] || die "exit code $code: $(grep -i error "$dir/out" | head -3)"
        n=$(streams_with_bytes)
        [ "$n" = 128 ] && return
        sleep 2
    done
    die "$n of 128 streams with data: $(grep -i error "$dir/out" | head -3)"
}

# The server goes back to one connected socket, and to TCP, after sharing one.
case_udp_one_after_many() {
    client_exe=$old_client
    start_server -B 127.0.0.1
    udp_test 4 -t 1 -P 4
    udp_test 1 -t 1
    text_client 15 -t 1
    [ $code = 0 ] && [ "$(streams_with_bytes)" = 1 ] || die "TCP: exit code $code: $(tail -3 "$dir/out")"
}

# A test that does not get as far as its end must not leave the shared socket
# behind, or the next one gets no streams.
case_udp_after_failure() {
    client_exe=$old_client
    start_server -B 127.0.0.1
    local idle
    idle=$(listens)
    start_half_a_client 4 2
    kill -9 $half
    wait $half 2>/dev/null
    server_is_idle $idle
    [ "$(grep -c " connected to " "$dir/server")" = 2 ] || die "not two streams: $(cat "$dir/server")"
    udp_test 2 -t 1 -P 2

    # The same for a client that vanishes during its test.
    local connected gone
    connected=$(grep -c " connected to " "$dir/server")
    idle=$(listens)
    "$client_exe" -c 127.0.0.1 -p $port -u -P 4 -b 1M -t 30 >"$dir/gone" 2>&1 &
    gone=$!
    wait_lines $((connected + 4)) " connected to "
    sleep 1
    kill -9 $gone
    wait $gone 2>/dev/null
    server_is_idle $idle
    udp_test 2 -t 1 -P 2
}

# Datagrams that belong to no stream change nothing, neither while the streams
# are being set up nor during the test.
case_udp_stray() {
    client_exe=$old_client
    start_server -B 127.0.0.1

    local idle
    idle=$(listens)
    start_half_a_client 2 2 strays
    [ "$(cat "$dir/half")" = "9 10 1 2" ] || die "the server sent the states $(cat "$dir/half")"
    kill -9 $half
    wait $half 2>/dev/null
    server_is_idle $idle
    [ "$(grep -c " connected to " "$dir/server")" = 2 ] || die "during setup: $(cat "$dir/server")"

    # One stream is accepted in another way, in which the sender of the first
    # datagram becomes the client. Forward and with -R.
    local way before
    for way in '' '"reverse":true,'; do
        idle=$(listens)
        before=$(grep -c " connected to " "$dir/server")
        start_half_a_client 1 1 strays $way
        [ "$(cat "$dir/half")" = "9 10 1 2" ] || die "one stream $way: the server sent the states $(cat "$dir/half")"
        kill -9 $half
        wait $half 2>/dev/null
        server_is_idle $idle
        [ "$(grep -c " connected to " "$dir/server")" = $((before + 1)) ] ||
            die "one stream $way: during setup: $(cat "$dir/server")"
    done

    # A busy computer can send them after the test, which would show nothing.
    local connected sender total try
    for try in 1 2 3; do
        connected=$(grep -c " connected to " "$dir/server")
        rm -f "$dir/sent"
        ( wait_lines $((connected + 2)) " connected to "; strays 0.05; echo $EPOCHREALTIME >"$dir/sent" ) &
        sender=$!
        udp_test 2 -t 6 -P 2
        wait $sender && [ -s "$dir/sent" ] || die "the datagrams were not sent"
        # One that was counted would look like millions of lost datagrams.
        total=$(awk '/^\[ *[0-9]+\].* receiver *$/ { split($(NF - 2), n, "/"); if (n[2] > 100000) print n[2] }' "$dir/out")
        [ -z "$total" ] || die "a stream counts $total datagrams"
        awk -v sent="$(cat "$dir/sent")" -v done="$client_done" 'BEGIN { exit !(sent + 0 < done + 0) }' && return
    done
    die "the datagrams were never sent before the test ended"
}

# cpu_ms: the CPU time that the server has used
cpu_ms() { awk -v hz=$(getconf CLK_TCK) '{ print int(($14 + $15) * 1000 / hz) }' /proc/$server/stat; }

# silent_setup PARAMETERS: a client asks for a test and then says nothing. One
# that comes meanwhile is told that the server is busy, the server does not spin,
# and others that keep coming do not keep the setup going: one is served. The
# server needs -V, which makes it write that it ends a setup.
silent_setup() {
    local idle used second i try states over
    # A busy computer can start the second client after the setup has ended. It
    # is then served, or reset while the server waits for the silent client.
    for try in 1 2 3; do
        idle=$(listens)
        over=$(grep -c "Server restart" "$dir/server")
        start_partway silent_client "$1"
        read -r states <"$dir/half"
        [ "$states" = "9 10" ] || die "'$1': the server sent the states $states"
        # What the server had written when this client ended, not later.
        ( timeout 40 "$exe" -c 127.0.0.1 -p $port -t 1 >"$dir/second" 2>&1
          grep -c "Server restart" "$dir/server" >"$dir/over" ) &
        second=$!
        used=$(cpu_ms)
        sleep 3
        used=$(($(cpu_ms) - used))
        [ $used -lt 1500 ] || die "'$1': with a second client the server used $used ms of CPU time in 3 s"
        wait $second
        ! grep -q "server is busy" "$dir/second" || break
        # While the setup runs, any other answer is a fault.
        [ "$(cat "$dir/over")" -gt $over ] && [ $try != 3 ] ||
            die "'$1': a second client was not told that the server is busy: $(tail -3 "$dir/second")"
        kill $half 2>/dev/null
        wait $half 2>/dev/null
        # The server listens again after the setup, and after a test it served.
        server_is_idle $idle
        ! grep -q "iperf Done" "$dir/second" || server_is_idle $((idle + 1))
    done
    for ((i = 0; i < 15; i++)); do
        client 30 -t 1 -b 10M
        [ $code != 0 ] || break
        sleep 1
    done
    [ $code = 0 ] || die "'$1': the setup did not end: $(grep '"error"' "$dir/json")"
    kill $half 2>/dev/null
    wait $half 2>/dev/null
    server_is_idle $((idle + 1))
}

# call_busy_server: connect, setting $caller. If the server answers and ends its
# side before MSYS2's connect() is done, that says "Connection reset by peer",
# although nothing was reset, so then try again.
call_busy_server() {
    local try error
    for ((try = 0; try < 20; try++)); do
        { exec {caller}<>/dev/tcp/127.0.0.1/$port; } 2>"$dir/connect" && return
        read -r error <"$dir/connect"
        [[ $error == *"reset by peer"* ]] || break
    done
    die "cannot connect: $error"
}

# A healthy but slow client's caller: told that the server is busy, then a pause.
# It starts no process, not even a client: on a busy computer that alone can take
# longer than the server's limit. $dir/nap must exist.
busy_then_nap() {
    local caller nap byte
    call_busy_server
    byte $caller && [ $byte = 255 ] ||                           # ACCESS_DENIED
        die "during a slow setup: a caller was not told that the server is busy"
    exec {caller}>&-
    exec {nap}<>"$dir/nap"
    read -r -t 2 -u $nap _
    exec {nap}>&-
}

# A connection that says nothing, ahead of a client's two streams: the server
# waits 10 s for its cookie. That the limit passes meanwhile must not end a setup
# whose streams are there.
silent_first() {
    local ctrl silent one two states idle byte
    idle=$(listens)
    ask_server '{"tcp":true,"time":1,"parallel":2,"len":1000}'
    exec {silent}<>/dev/tcp/127.0.0.1/$port || die "cannot connect"
    exec {one}<>/dev/tcp/127.0.0.1/$port || die "cannot connect"
    printf '%-36s\0' half-a-client >&$one
    exec {two}<>/dev/tcp/127.0.0.1/$port || die "cannot connect"
    printf '%-36s\0' half-a-client >&$two
    byte $ctrl 30; states+=" $byte"                              # TEST_START
    byte $ctrl; states+=" $byte"                                 # TEST_RUNNING
    exec {ctrl}>&- {silent}>&- {one}>&- {two}>&-
    [ "$states" = "9 10 1 2" ] || die "a silent connection ahead: the server sent the states $states"
    server_is_idle $idle
}

# late_caller PARAMETERS CALLER-SAYS: a caller that comes late in a silent setup,
# after 5 s of 8, must not give the setup another 8 s.
late_caller() {
    local ctrl caller states idle nap begun now called ended try byte
    [ -p "$dir/nap" ] || mkfifo "$dir/nap"
    for try in 1 2 3; do
        idle=$(listens)
        ask_server "$1"
        begun=$EPOCHREALTIME
        exec {nap}<>"$dir/nap"
        read -r -t 5 -u $nap _
        exec {nap}>&-
        # A busy computer can make the caller so late that the setup has ended.
        # It would be taken for the next client, or find no server. Starting a
        # program to compare the times could itself take that long.
        now=$EPOCHREALTIME
        if ((${now//[!0-9]/} - ${begun//[!0-9]/} >= 7000000)); then
            [ $try != 3 ] || die "'$1': the caller was never in time"
            exec {ctrl}>&-
            server_is_idle $idle
            continue
        fi
        call_busy_server
        printf "$2" >&$caller
        called=$EPOCHREALTIME
        byte $ctrl 30; states+=" $byte"                          # SERVER_ERROR
        ended=$EPOCHREALTIME
        exec {ctrl}>&- {caller}>&-
        [ "$states" = "9 10 254" ] || die "'$1': the server sent the states $states"
        server_is_idle $idle
        # A busy computer can make the caller so late that it shows nothing.
        awk -v b=$begun -v c=$called 'BEGIN { exit !(c - b < 7) }' && break
        [ $try != 3 ] || die "'$1': the caller was never in time"
    done
    awk -v b=$begun -v e=$ended 'BEGIN { exit !(e - b > 7 && e - b < 11) }' ||
        die "'$1': a setup with a limit of 8 s ended after $(awk -v b=$begun -v e=$ended 'BEGIN { print e - b }') s"
}

# --rcv-timeout ends a test whose client has gone silent, and the server then
# serves the next one.
case_udp_timeout() {
    client_exe=$old_client
    # Long enough for a busy computer to run half_a_client between its streams.
    start_server -B 127.0.0.1 --rcv-timeout 5000
    local idle
    idle=$(listens)
    start_half_a_client 2 2
    server_is_idle $idle
    kill -9 $half
    wait $half 2>/dev/null
    idle=$(listens)
    text_client 15 -t 1
    [ $code = 0 ] && [ "$(streams_with_bytes)" = 1 ] || die "TCP: exit code $code: $(tail -3 "$dir/out")"
    server_is_idle $idle
    udp_test 2 -t 1 -P 2

    # The same during the setup, while stray datagrams keep arriving.
    local sender
    idle=$(listens)
    start_half_a_client 2 1
    strays 1 2>/dev/null &
    sender=$!
    server_is_idle $idle
    kill -0 $sender 2>/dev/null || die "the server waited until the datagrams stopped"
    kill $sender $half
    wait $sender $half 2>/dev/null
    udp_test 2 -t 1 -P 2
    kill $server

    # The same while another client connects, with the longer limit that
    # setup_timeout explains.
    start_server -B 127.0.0.1 --rcv-timeout 10000 -V
    silent_setup '{"udp":true,"time":10,"parallel":2,"len":1000}'
    kill $server
}

# The same for the other kinds of setup, and a slow setup that must not end. The
# limit is long because starting a process can take half a second on a busy
# computer, and each step here starts several.
case_setup_timeout() {
    start_server -B 127.0.0.1 --rcv-timeout 10000 -V
    silent_setup '{"udp":true,"reverse":true,"time":10,"parallel":2,"len":1000}'
    silent_setup '{"tcp":true,"time":10,"parallel":2,"len":1000}'
    silent_setup '{"tcp":true,"reverse":true,"time":10,"parallel":2,"len":1000}'

    # A slow setup is not a stalled one: the wait starts again with each stream.
    # Here it takes longer than --rcv-timeout altogether, with callers.
    local idle
    idle=$(listens)
    mkfifo "$dir/nap"
    start_half_a_client 6 6 busy_then_nap
    [ "$(cat "$dir/half")" = "9 10 1 2" ] || die "a slow setup: the server sent the states $(cat "$dir/half")"
    kill -9 $half
    wait $half 2>/dev/null
    server_is_idle $idle
    udp_test 2 -t 1 -P 2
    kill $server

    start_server -B 127.0.0.1 --rcv-timeout 3000
    silent_first
    kill $server

    # The limit counts from the last stream, not from the last caller.
    start_server -B 127.0.0.1 --rcv-timeout 8000
    late_caller '{"tcp":true,"time":10,"parallel":2,"len":1000}' "$(printf '%-36s' another-client)\\0"
    late_caller '{"udp":true,"reverse":true,"time":10,"parallel":2,"len":1000}' ''
    kill $server
}

# A second server on the same port must fail, whichever form of address it uses,
# unless the two really are separate.
case_port_in_use() {
    local first second
    for first in "" -4 "-B 127.0.0.1"; do
        start_server $first
        for second in "" -4 "-B 127.0.0.1"; do
            timeout 45 "$exe" -s -1 -p $port $second >"$dir/second" 2>&1
            local code=$?
            [ $code != 0 ] && [ $code != 124 ] || die "'$second' after '$first': exit code $code"
            grep -qi "in use" "$dir/second" || die "'$second' after '$first': unclear error: $(cat "$dir/second")"
        done
        kill $server
    done
    start_server -4
    "$exe" -s -1 -p $port -6 --forceflush >"$dir/second" 2>&1 &
    second=$!
    wait_for_text 45 "Server listening" "$dir/second" $second
    kill $second 2>/dev/null
    wait $second 2>/dev/null
    grep -q "Server listening" "$dir/second" || die "IPv6 server refused beside an IPv4 one: $(cat "$dir/second")"
}

# A client that comes during a test must be told that the server is busy.
case_busy() {
    start_server
    timeout 100 "$exe" -c 127.0.0.1 -p $port -t 90 >"$dir/first" 2>&1 &
    local first=$! i
    wait_for_text 45 "Accepted connection" "$dir/server" $server
    sleep 1
    for i in 1 2 3 4 5; do
        client 30 -t 1
        [ $code != 0 ] || die "a second test ran at the same time"
        grep -q "server is busy" "$dir/json" || die "attempt $i: unclear error: $(grep '"error"' "$dir/json")"
    done
    kill -0 $first 2>/dev/null || die "the first test stopped: $(tail -2 "$dir/first")"
}

# A client that comes while a test's results are exchanged is told that the server
# is busy, and its socket gets the number of a stream socket just closed. The
# server must not close that number again: the caller would be reset, and what
# sends it the answer could go on to close a socket of the next test. The test
# before it is one stream by hand, to place the caller. Each round takes about a
# second and a half, and without that fix the caller is reset within a few.
case_busy_at_end() {
    local round ctrl one caller states byte results length i idle
    results='{"cpu_util_total":0,"cpu_util_user":0,"cpu_util_system":0,"sender_has_retransmits":0,"streams":[{"id":1,"bytes":0,"retransmits":0,"jitter":0,"errors":0,"packets":0,"start_time":0,"end_time":1}]}'
    printf -v length %04x ${#results}
    start_server
    for ((round = 1; round <= 10; round++)); do
        idle=$(listens)
        ask_server '{"tcp":true,"time":10,"parallel":1,"len":1000}'
        exec {one}<>/dev/tcp/127.0.0.1/$port || die "cannot connect"
        printf '%-36s\0' half-a-client >&$one
        byte $ctrl; states+=" $byte"                             # TEST_START
        byte $ctrl; states+=" $byte"                             # TEST_RUNNING
        printf '\x04' >&$ctrl                                    # TEST_END
        byte $ctrl; states+=" $byte"                             # EXCHANGE_RESULTS
        [ "$states" = "9 10 1 2 13" ] || die "round $round: the server sent the states $states"
        call_busy_server
        printf '%-36s\0' another-client >&$caller
        # The results and IPERF_DONE together: the server then takes the caller
        # and ends the test in the same breath.
        printf "\\0\\0\\x${length:0:2}\\x${length:2}%s\\x10" "$results" >&$ctrl
        # The server's results, then DISPLAY_RESULTS.
        for ((i = 0; i < 4; i++)); do byte $ctrl; done
        IFS= read -r -d $'\x0e' -t 10 -u $ctrl || die "round $round: no results from the server"
        exec {ctrl}>&- {one}>&-
        # The next test, at once: what sends the answer gives up after half a
        # second. The client takes longer to start than the server to listen.
        client 30 -t 1 -P 4
        [ $code = 0 ] || die "round $round: the next test: $(grep '"error"' "$dir/json")"
        byte $caller && [ $byte = 255 ] ||                       # ACCESS_DENIED
            die "round $round: the caller was not told that the server is busy"
        exec {caller}>&-
        # Two tests have ended. Until the server listens again, the next round
        # would be told that it is busy, or be reset.
        wait_lines $((idle + 2)) "Server listening"
    done
}

# Windows' default of 64 KB is too small for fast UDP, so a receiver asks for
# 4 MB. A sender keeps the default, and -w sets both ends.
case_udp_buffer() {
    start_server --debug=1
    client 15 -u -b 10M -t 1
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    local n; n=$(json_number rcvbuf_actual)
    [ "${n:-0}" -gt 0 ] && [ "$n" -lt 4194304 ] || die "a sending client has a receive buffer of ${n:-unknown}"
    grep -q "RCVBUF is 4194304" "$dir/server" || die "receiving server: $(grep -m1 RCVBUF "$dir/server")"
    client 15 -u -b 10M -t 1 -R
    [ $code = 0 ] || die "-R: $(grep '"error"' "$dir/json")"
    n=$(json_number rcvbuf_actual)
    [ "$n" = 4194304 ] || die "a receiving client has a receive buffer of ${n:-unknown}"
    local options said seen=0
    for options in "" -R; do
        client 15 -u -b 10M -t 1 -w 256K $options
        [ $code = 0 ] || die "-w 256K $options: $(grep '"error"' "$dir/json")"
        n=$(json_number rcvbuf_actual)
        [ "$n" = 262144 ] || die "-w 256K $options: receive buffer of ${n:-unknown}"
        said=$(grep -c "RCVBUF is 262144" "$dir/server")
        [ "$said" -gt "$seen" ] || die "-w 256K $options: the server: $(grep RCVBUF "$dir/server" | tail -1)"
        seen=$said
    done
    # The socket that several streams share gets the same sizes, once.
    local size idle
    # A new server, so that no earlier test is still being written to its log.
    kill $server
    start_server -B 127.0.0.1 --debug=1
    for options in "" "-w 256K"; do
        size=4194304
        [ -z "$options" ] || size=262144
        seen=$(grep -c "RCVBUF is" "$dir/server")
        idle=$(listens)
        client 15 -u -b 10M -t 1 -P 2 $options
        [ $code = 0 ] || die "-P 2 $options: $(grep '"error"' "$dir/json")"
        server_is_idle $idle
        said=$(grep "RCVBUF is" "$dir/server" | tail -n +$((seen + 1)))
        [ "$(grep -c . <<<"$said")" = 1 ] && grep -q "is $size," <<<"$said" ||
            die "-P 2 $options: the shared socket: $said"
    done
    kill $server
}

# whole_datagrams SIZE WHAT: in the client's JSON, the sender counted a datagram
# for every SIZE bytes, none arrived out of order, and most arrived.
whole_datagrams() {
    local bytes packets lost
    bytes=$(value sum_sent bytes)
    packets=$(value sum_sent packets)
    [ "${packets:-0}" -gt 0 ] && [ $((packets * $1)) = "$bytes" ] ||
        die "$2: ${packets:-no} datagrams for $bytes bytes"
    lost=$(value sum_received lost_packets)
    [ $((${lost:-$packets} * 2)) -lt "$packets" ] || die "$2: $lost of $packets datagrams lost"
    ! grep '"out_of_order":' "$dir/json" | grep -qv '"out_of_order":[[:space:]]*0\b' ||
        die "$2: datagrams out of order"
}

# --gsro hands Windows many datagrams in one write. Then a client without it, on
# the same server, sends single datagrams again.
case_gsro() {
    start_server -B 127.0.0.1
    local options idle
    for options in "" -R "-P 4" "-P 4 -R"; do
        idle=$(listens)
        client 30 -u --gsro -l 1448 -b 1G -t 2 $options
        [ $code = 0 ] || die "--gsro $options: exit code $code: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
        ! grep -q "not supported\|sending without it\|Windows refused" "$dir/error" || die "--gsro $options: $(cat "$dir/error")"
        [ "$(json_number gso)" = 1 ] || die "--gsro $options: the option is off"
        whole_datagrams 1448 "--gsro $options"
        server_is_idle $idle
    done
    for options in "" -R "-P 4 -R"; do
        idle=$(listens)
        client 30 -u -l 4000 -b 50M -t 1 $options
        [ $code = 0 ] || die "without --gsro $options: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
        [ "$(json_number gso)" = 0 ] || die "without --gsro $options: the option is on"
        whole_datagrams 4000 "without --gsro $options"
        server_is_idle $idle
    done
    ! grep -q "sending without it\|Windows refused" "$dir/server" || die "server: $(grep -m1 gsro "$dir/server")"
    kill $server
}

# The end of a test must not wait for a paced sender to finish its sleep. A busy
# computer can be late as well, so one good try out of three is enough.
case_ends_on_time() {
    start_server
    local try ms
    for try in 1 2 3; do
        client 15 -b 5M -t 1
        [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
        ms=$(test_ms)
        [ "${ms:-0}" -ge 900 ] && [ "$ms" -le 1020 ] && return
        sleep 1
    done
    die "the server says that a 1 s test took ${ms:-unknown} ms"
}

# Intervals need a timer finer than the 15.6 ms of Windows.
case_intervals() {
    start_server
    local try off n median
    for try in 1 2 3; do
        client 15 -t 2 -i 0.1
        [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
        # How far each interval is from 100 ms.
        off=$(awk '$1 == "\"sum\":" { inside = 1 }
            inside && $1 == "\"seconds\":" { d = $2 * 1000 - 100; printf "%.3f\n", d < 0 ? -d : d; inside = 0 }' \
            "$dir/json" | sort -g)
        n=$(grep -c . <<<"$off")
        median=$(sed -n "$(((n + 1) / 2))p" <<<"$off")
        [ "$n" -ge 18 ] && awk -v m="$median" 'BEGIN { exit !(m <= 3) }' && return
        sleep 1
    done
    die "$n intervals, typically ${median:-unknown} ms away from 100 ms"
}

# Windows may ignore the value, or refuse it, but the test must run.
case_tos() {
    start_server
    local options said
    for options in "-S 0x10" "-6 -c ::1 -S 0x10" "-6 -c ::1 -R --dscp cs1" "-u -S 0x10" "-6 -c ::1 -u -S 0x10" \
        "-S 1" "-6 -c ::1 -u -S 1"; do
        client 15 -t 1 $options
        [ $code = 0 ] || die "'$options': $(grep '"error"' "$dir/json")"
        # Some versions of Windows refuse a value with ECN bits, and then iperf3
        # says so; test_tos_warning compares the words with what Windows does.
        case $options in *"-S 1") said="(refused|may ignore)" ;; *) said="may ignore" ;; esac
        grep -Eq "Windows $said the requested TOS/DSCP value" "$dir/error" ||
            die "'$options': $(head -3 "$dir/error")"
    done
}

# no_answer_expected LOG: the client's connect to 192.0.2.1 did not wait, since
# there is no route to it, or something here refuses it
no_answer_expected() { grep -Eqi "unable to connect.*(unreachable|no route|refused)" "$1"; }

# Only the connect is timed: a busy computer can take seconds to start the client,
# which opens its log file just before it connects. Windows would wait 21 s.
case_connect_timeout() {
    local client nap begun ended code took
    mkfifo "$dir/nap"
    exec {nap}<>"$dir/nap"
    timeout 60 "$exe" -c 192.0.2.1 -t 1 -J --connect-timeout 1000 --logfile "$dir/log" >"$dir/error" 2>&1 &
    client=$!
    while [ ! -e "$dir/log" ] && kill -0 $client 2>/dev/null; do
        read -r -t 0.05 -u $nap _
    done
    begun=$EPOCHREALTIME
    wait $client
    code=$?
    ended=$EPOCHREALTIME
    [ $code != 0 ] && [ $code != 124 ] || die "exit code $code"
    ! no_answer_expected "$dir/log" || skip "this network answers for 192.0.2.1: $(cat "$dir/log")"
    grep -q "unable to connect.*timed out" "$dir/log" || die "unclear error: $(cat "$dir/error" "$dir/log")"
    awk -v b=$begun -v e=$ended 'BEGIN { exit !(e - b < 8) }' ||
        die "connecting took $(awk -v b=$begun -v e=$ended 'BEGIN { print e - b }') s"
    # The client opens its log just before it connects and writes to it when the
    # connect has failed. The file's own times hold however late this shell is.
    took=$(stat -c '%.9W %.9Y' "$dir/log" | awk '{ print $2 - $1 }')
    awk -v t=$took 'BEGIN { exit !(t >= 0.9) }' || die "gave up after $took s, not 1 s"
}

case_json_stream() {
    start_server -1
    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 2 --json-stream >"$dir/json" 2>&1 || die "exit code $?"
    [ "$(grep -c '^{"event":"interval"' "$dir/json")" -ge 2 ] || die "too few intervals: $(head -c 300 "$dir/json")"
    grep -q '^{"event":"end"' "$dir/json" || die "no end event"
}

# refused NAME [client options]: the client itself must refuse, naming NAME
refused() {
    local name=$1; shift
    timeout 45 "$exe" -c 127.0.0.1 -p $port "$@" >"$dir/out" 2>&1
    local code=$?
    [ $code != 0 ] && [ $code != 124 ] || die "'$*': exit code $code"
    grep -qF -e "$name is not available on Windows" "$dir/out" || die "'$*': $(head -3 "$dir/out")"
}

# server_refuses TEXT [client options]: the server must refuse, and the client
# must show why
server_refuses() {
    local text=$1; shift
    local idle
    idle=$(listens)
    text_client 15 -t 1 "$@"
    [ $code != 0 ] || die "'$*' was accepted"
    grep -qF -e "SERVER ERROR - $text" "$dir/out" || die "'$*': $(head -3 "$dir/out")"
    ! grep -q "errno" "$dir/out" || die "'$*': a stray errno: $(grep -m1 errno "$dir/out")"
    server_is_idle $idle
}

# accepted [client options]: these must not be refused
accepted() {
    local idle
    idle=$(listens)
    text_client 15 -t 1 "$@"
    [ $code = 0 ] || die "'$*': exit code $code: $(grep -i error "$dir/out" | head -3)"
    server_is_idle $idle
}

# informs TEXT [options]: these print and end, whatever follows
informs() {
    local text=$1; shift
    timeout 45 "$exe" "$@" >"$dir/out" 2>&1 || die "'$*': exit code $?: $(head -3 "$dir/out")"
    grep -q "$text" "$dir/out" || die "'$*': $(head -3 "$dir/out")"
}

case_unsupported() {
    informs "^Usage: iperf3" --help --sctp
    informs "^Usage: iperf3" -h -m
    informs "^Usage: iperf3" --he --sctp
    informs "^Usage: iperf3" -Vh --nstreams 2
    informs "^Usage: iperf3" -hm
    informs "^iperf " --version --sctp
    informs "^iperf " -v -L 5
    informs "^iperf " --version -L 5
    informs "^iperf " -vm

    start_server
    # The other way round, the option is refused.
    refused "--sctp" --sctp --help
    refused "-m (--mptcp)" -mv
    refused "-L (--flowlabel)" -L 5 --version
    refused "--sctp" --sctp
    refused "--sctp" --sct
    refused "-X (--xbind)" -X lo
    refused "-X (--xbind)" --xbind=lo
    refused "--nstreams" --nstreams 2
    refused "-m (--mptcp)" -m
    refused "-m (--mptcp)" --mptcp
    refused "-m (--mptcp)" -Vm
    refused "-m (--mptcp)" -t1 -m
    refused "-L (--flowlabel)" -L 5
    refused "-L (--flowlabel)" -L5
    refused "-L (--flowlabel)" --flowlabel 5
    refused "--fq-rate" --fq-rate 1M
    refused "--fq-rate" --fq-rate=1M
    refused "--fq-rate" --bidir --fq-rate 1M
    refused "--no-fq-socket-pacing" --no-fq-socket-pacing
    refused "-Z (--zerocopy)" -Z
    refused "-Z (--zerocopy)" -4Z
    refused "-Z (--zerocopy)" --zero
    refused "-Z (--zerocopy)" --bidir -Z
    refused "--skip-rx-copy" -R --skip-rx-copy
    refused "--skip-rx-copy" --skip-rx-copy --bidir

    # What the server would have to do is for the server to refuse, or, as a
    # Windows server does with pacing, to warn about.
    server_refuses "this OS does not support sendfile" -R -Z
    server_refuses "this OS does not support --skip-rx-copy" --skip-rx-copy
    local options from
    for options in "-R --fq-rate 1M" "--fq-rate=1M -R" "-u -R --fq-rate 1M"; do
        from=$(($(wc -l <"$dir/server") + 1))
        accepted $options
        tail -n +$from "$dir/server" |
            grep -qF -e "warning: --fq-rate is not available on Windows; this server sends without it" ||
            die "'$options': the server did not get it: $(tail -3 "$dir/server")"
    done
    # Zero asks for no pacing.
    accepted --fq-rate 0
    # An older client shows the refusal too.
    if [ "$old_client" != "$exe" ]; then
        client_exe=$old_client
        server_refuses "this OS does not support sendfile" -R -Z
        client_exe=
    fi

    # A value that looks like an option is a value.
    accepted -T -Z
    accepted -T --sctp
    accepted --title=-m
    accepted --extra-data -L
    accepted -T-Z
    accepted -- --sctp

    timeout 45 "$exe" --help >"$dir/out" 2>&1
    grep -- "--zerocopy" "$dir/out" | grep -q "remote-end only" || die "help: $(grep -- "--zerocopy" "$dir/out")"
    grep -- "--fq-rate" "$dir/out" | grep -q "remote-end only" || die "help: $(grep -- "--fq-rate" "$dir/out")"
    # Here -n and -k do not go on until the end of the interval.
    local text
    for text in "--bytes" "--blockcount"; do
        grep -A1 -- "$text" "$dir/out" | grep -q "transmit until the client has sent or received" &&
            ! grep -A1 -- "$text" "$dir/out" | grep -q "end of the interval" ||
            die "help: $(grep -A1 -- "$text" "$dir/out")"
    done
    kill $server
}

# --bind-dev and host%device. Interface 1 is the loopback interface.
case_bind_dev() {
    local options address other
    for options in "" "-u -b 50M" "-4" "-4 -u -b 50M" "-6" "-6 -u -b 50M"; do
        address=127.0.0.1
        case $options in -6*) address=::1 ;; esac
        start_server -1 -B $address
        client 15 -c $address $options --bind-dev 1 -t 1
        [ $code = 0 ] || die "'$options': exit code $code: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
        received
        server_exits_ok
    done
    start_server -1 -B 127.0.0.1
    client 15 -c 127.0.0.1%1 -t 1
    [ $code = 0 ] || die "host%device: exit code $code: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
    received
    server_exits_ok

    port=9
    client 15 --bind-dev nothing -t 1
    [ $code != 0 ] || die "an unknown interface was accepted"
    grep -q 'nothing' "$dir/json" "$dir/error" || die "the error does not name it: $(cat "$dir/json" "$dir/error")"
    ! grep -q 'permissions' "$dir/json" "$dir/error" || die "the error blames permissions: $(cat "$dir/json" "$dir/error")"
    # A refused connection and a lookup that fails, here of an IPv4 address as
    # IPv6, are not the interface's fault.
    for options in "-c 127.0.0.1" "-6 -c 127.0.0.1"; do
        client 20 $options --bind-dev 1 -t 1
        [ $code != 0 ] || die "'$options' connected to port $port"
        ! grep -q 'may be down' "$dir/error" || die "'$options' blames the interface: $(cat "$dir/error")"
    done
    # A link-local address keeps its %scope, which names no --bind-dev interface.
    client 15 -c 'fe80::1%99999' -t 1 --connect-timeout 2000
    [ $code != 0 ] || die "fe80::1%99999 connected"
    ! grep -q 'no network interface' "$dir/json" "$dir/error" ||
        die "the scope of a link-local address was taken as an interface: $(cat "$dir/json" "$dir/error")"
    for options in "--bind-dev 1" "-B 127.0.0.1%1"; do
        timeout 45 "$exe" -s -p 9 $options >"$dir/out" 2>&1
        code=$?
        [ $code != 0 ] && [ $code != 124 ] || die "server with $options: exit code $code"
        grep -q 'use -B' "$dir/out" || die "server with $options: $(head -3 "$dir/out")"
        grep -q 'client only' "$dir/out" || die "server with $options: $(head -3 "$dir/out")"
    done

    # The loopback runs above work without the option too. Another interface
    # cannot reach a loopback address. PowerShell's property names and numbers
    # do not depend on the language of Windows.
    other=$("$SYSTEMROOT/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -Command \
        '(Get-NetIPInterface -AddressFamily IPv4 | Where-Object InterfaceIndex -ne 1 | Select-Object -First 1).InterfaceIndex' |
        tr -d '\r')
    [ -n "$other" ] || skip "only the loopback interface: cannot show that --bind-dev is applied"
    start_server -B 127.0.0.1
    for options in "--bind-dev $other" "-u --bind-dev $other"; do
        client 15 $options -t 1 --connect-timeout 3000
        [ $code != 0 ] || die "'$options' reached a loopback address"
        grep -q 'address not available' "$dir/json" || die "'$options': $(grep '"error"' "$dir/json")"
        grep -q "network interface \"$other\" may be down or have no address" "$dir/error" ||
            die "'$options': no line about the interface: $(cat "$dir/error")"
    done
    kill $server
    wait $server 2>/dev/null || :     # it was killed
}

# What a Windows server cannot apply when it sends, it says, and goes on. This
# client refuses the options, so the parameters are sent from here. It says so
# where its other messages go, and what it refuses it names there too.
case_server_warns() {
    local server_log=$dir/log
    start_server -B 127.0.0.1 --logfile "$server_log"
    local ctrl states idle option key way text
    for option in "fqrate --fq-rate" "flowlabel -L (--flowlabel)"; do
        key=${option%% *}
        text="warning: ${option#* } is not available on Windows; this server sends without it"
        for way in reverse bidirectional; do
            idle=$(listens)
            ask_server '{"tcp":true,"'$way'":true,"time":1,"parallel":1,"len":1000,"'$key'":5}'
            exec {ctrl}>&-
            [ "$(echo $states)" = "9 10" ] || die "$key, $way: the server sent the states $states"
            server_is_idle $idle
            grep -qF -e "$text" "$server_log" ||
                die "$key, $way: no warning in the log: $(grep -i warn "$server_log" "$dir/server")"
        done
    done
    # A server that only receives has nothing to apply, and zero asks for nothing.
    local warnings parameters
    warnings=$(grep -c "warning:" "$server_log")
    for parameters in '"fqrate":5,"flowlabel":5' '"reverse":true,"fqrate":0,"flowlabel":0'; do
        idle=$(listens)
        ask_server '{"tcp":true,"time":1,"parallel":1,"len":1000,'"$parameters"'}'
        exec {ctrl}>&-
        server_is_idle $idle
        [ "$(grep -c "warning:" "$server_log")" = "$warnings" ] &&
            ! grep -q "warning:" "$dir/server" || die "$parameters: the server warned"
    done
    server_refuses "this OS does not support sendfile" -R -Z
    grep -qF -e "-Z (--zerocopy) is not available on Windows" "$server_log" ||
        die "-Z: the server's log: $(tail -3 "$server_log")"
    server_refuses "this OS does not support --skip-rx-copy" --skip-rx-copy
    grep -qF -e "--skip-rx-copy is not available on Windows" "$server_log" ||
        die "--skip-rx-copy: the server's log: $(tail -3 "$server_log")"
    kill $server
    wait $server 2>/dev/null

    # With -J they are part of the server's JSON output, which stays JSON.
    local python; python=${PYTHON:-$(command -v python || command -v python3)}
    "$exe" -s -1 -J -B 127.0.0.1 -p $port >"$dir/server" 2>&1 &
    server=$!
    ask_server '{"tcp":true,"reverse":true,"time":1,"parallel":1,"len":1000,"fqrate":5,"flowlabel":5}'
    exec {ctrl}>&-
    server_exits_ok
    [ "$(head -c 1 "$dir/server")" = "{" ] || die "-J: not JSON: $(head -3 "$dir/server")"
    for text in "warning: --fq-rate is not" "warning: -L (--flowlabel) is not"; do
        grep -qF -e "$text" "$dir/server" || die "-J: no '$text'"
    done
    [ -z "$python" ] || "$python" -c 'import json, sys
assert len(json.load(sys.stdin)["start"]["warnings"]) == 2' <"$dir/server" || die "-J: bad JSON"

    # So is why a test is refused.
    local refused name i byte
    for refused in '"reverse":true,"zerocopy":1|-Z (--zerocopy)' '"skip_rx_copy":1|--skip-rx-copy'; do
        name=${refused#*|}
        "$exe" -s -1 -J -B 127.0.0.1 -p $port >"$dir/server" 2>&1 &
        server=$!
        ask_server '{"tcp":true,"time":1,"parallel":1,"len":1000,'"${refused%|*}"'}'
        # After the state come two error numbers. The server waits until its
        # client has closed, and unread bytes would reset the connection.
        for ((i = 0; i < 8; i++)); do byte $ctrl; done
        exec {ctrl}>&-
        server_exits_ok
        [ "$states" = "9 254" ] || die "-J, $name: the server sent the states $states"
        [ "$(head -c 1 "$dir/server")" = "{" ] || die "-J, $name: not JSON: $(head -3 "$dir/server")"
        text="$name is not available on Windows; the test is refused"
        grep -qF -e "$text" "$dir/server" || die "-J, $name: no reason: $(head -c 600 "$dir/server")"
        [ -z "$python" ] || "$python" -c 'import json, sys
assert sys.argv[1] in json.load(sys.stdin)["start"]["warnings"]' "$text" <"$dir/server" ||
            die "-J, $name: not in start.warnings: $(head -c 600 "$dir/server")"
    done
}

case_refused() {
    port=9
    client 20 -t 1
    [ $code != 0 ] || die "connected to a closed port"
    grep -qi "refused" "$dir/json" || die "unclear error: $(grep '"error"' "$dir/json")"
}

# Ctrl+C. $breaker starts a program and sends the event after a delay.

need_breaker() { [ -x "$breaker" ] || die "$breaker not found; run build.sh --check first"; }

# go_when_connected LOG COUNT: let $breaker start its delay once the server's log
# has more than COUNT connections. It waits for the file that BREAK_AFTER names.
go_when_connected() {
    local i
    for ((i = 0; i < 300; i++)); do
        [ "$(grep -c "Accepted connection" "$1")" -le "$2" ] || break
        sleep 0.1
    done
    touch "$dir/go"
}

# break_server_up DELAY: run a server under $breaker, setting $pid, and wait until
# it listens. $breaker counts its DELAY from when $dir/go appears. Another program
# can have the port, or Windows can keep it for itself: then try another one.
break_server_up() {
    local try i
    for try in 1 2 3 4 5; do
        port=$((20000 + (RANDOM * 32768 + RANDOM) % 25000))
        rm -f "$dir/go"
        : >"$dir/out"
        BREAK_AFTER=$(cygpath -m "$dir/go") timeout 60 "$breaker" $1 \
            "$(windows_exe)" -s -p $port --forceflush >"$dir/out" 2>&1 &
        pid=$!
        for ((i = 0; i < 300; i++)); do
            grep -q "Server listening" "$dir/out" && return
            kill -0 $pid 2>/dev/null || break
            sleep 0.1
        done
        wait $pid               # $breaker ends by itself
    done
    die "server did not start: $(tail -3 "$dir/out")"
}

# stopped_within MS FILE: how long the program took to stop, from $breaker's output
stopped_within() {
    local ms; ms=$(sed -n 's/.*stopped after \([0-9]*\) ms.*/\1/p' "$2")
    # Every stop is shown with the result of its case, also one in time: how near
    # the limit a run came, and what the programs say about where the time went.
    echo "limit $1 ms: $(grep -h -e 'stopped after' -e '^signal' "$2" | tr '\n' ' ')" >>"$dir/times"
    [ -n "$ms" ] && [ "$ms" -le "$1" ] ||
        die "took ${ms:-too many} ms to stop: $(tail -n 3 "$2" "$dir/log" 2>/dev/null)"
}

case_break_idle_server() {
    need_breaker
    local pid
    break_server_up 500
    touch "$dir/go"
    wait $pid
    local code=$?
    [ $code = 0 ] || die "exit code $code: $(tail -3 "$dir/out")"
    grep -q "interrupt - the server has terminated" "$dir/out" || die "no message: $(tail -3 "$dir/out")"
    stopped_within 1500 "$dir/out"
}

case_break_client() {
    need_breaker
    start_server
    local options told=0 connected
    for options in "" "-R" "-P 4 --bidir" "-u -b 10M"; do
        connected=$(grep -c "Accepted connection" "$dir/server")
        rm -f "$dir/go"
        go_when_connected "$dir/server" $connected &
        BREAK_AFTER=$(cygpath -m "$dir/go") timeout 60 "$breaker" 1500 \
            "$(windows_exe)" -c 127.0.0.1 -p $port -t 50 $options >"$dir/out" 2>&1
        local code=$?
        [ $code = 0 ] || die "'$options': exit code $code: $(tail -3 "$dir/out")"
        grep -q "interrupt - the client has terminated" "$dir/out" || die "'$options': no message"
        grep -qE "receiver|sender" "$dir/out" || die "'$options': no final statistics"
        stopped_within 1500 "$dir/out"
        sleep 1
        [ "$(grep -c "the client has terminated" "$dir/server")" -gt $told ] || die "'$options': the server was not told"
        told=$(grep -c "the client has terminated" "$dir/server")
        client 15 -t 1
        [ $code = 0 ] || die "'$options': the server does not accept another test"
    done
    kill $server
}

case_break_server() {
    need_breaker
    local pid
    break_server_up 1500
    go_when_connected "$dir/out" 0 &
    client 60 -t 50
    wait $pid || die "server exit code $?: $(tail -3 "$dir/out")"
    [ $code != 0 ] || die "the client did not notice"
    grep -q "the server has terminated" "$dir/json" || die "unclear error: $(grep '"error"' "$dir/json")"
    stopped_within 1500 "$dir/out"
}

# 192.0.2.1 is reserved for documentation, so nothing answers there.
case_break_connecting() {
    need_breaker
    # The client opens its log file when it has its handler, just before it
    # connects. A busy computer can take seconds to get that far.
    BREAK_AFTER=$(cygpath -m "$dir/log") timeout 60 "$breaker" 1500 \
        "$(windows_exe)" -c 192.0.2.1 -t 1 --logfile "$dir/log" >"$dir/out" 2>&1
    [ $? != 98 ] || die "$(cat "$dir/out")"
    if grep -q "ended before" "$dir/out"; then
        ! no_answer_expected "$dir/log" || skip "no connect to wait in: $(cat "$dir/log")"
        die "the client ended by itself: $(tail -n 3 "$dir/out" "$dir/log")"
    fi
    stopped_within 1500 "$dir/out"
    grep -q "interrupt" "$dir/log" || die "no message: $(tail -n 3 "$dir/out" "$dir/log")"
}

# A UDP client whose packets are blocked waits up to 30 s for the first answer.
case_break_recv() {
    need_breaker
    # The event comes only once the program says that it is about to wait: until
    # then it has no handler, and the event would just end it.
    BREAK_AFTER=$(cygpath -m "$dir/go") timeout 60 "$breaker" 1000 \
        "${breaker%_break.exe}.exe" wait-in-recv >"$dir/out" 2>&1 &
    local pid=$! i
    for ((i = 0; i < 300; i++)); do
        grep -q "waiting in recv" "$dir/out" && break
        kill -0 $pid 2>/dev/null || break
        sleep 0.1
    done
    touch "$dir/go"
    wait $pid
    local code=$?
    [ $code = 0 ] || die "exit code $code: $(cat "$dir/out")"
    grep -q "ended before" "$dir/out" && die "it did not wait: $(cat "$dir/out")"
    stopped_within 1500 "$dir/out"
}

# ------------------------------------------- packaging and authentication

# Only DLLs that are part of Windows may be needed.
case_imports() {
    local names extra
    names=$(objdump -p "$(windows_exe)" | sed -n 's/^[[:space:]]*DLL Name: //p')
    [ -n "$names" ] || die "objdump found no DLL names"
    extra=$(grep -viE '^(kernel32|ws2_32|crypt32|bcrypt|iphlpapi|advapi32|user32|gdi32|winmm|api-ms-win-crt-.*)\.dll$' <<<"$names")
    [ -z "$extra" ] || die "needs $(echo $extra)"
}

case_standalone() {
    cp "$exe" "$dir/copy.exe"
    ( cd "$dir" && env -i SYSTEMROOT="$SYSTEMROOT" PATH=/c/Windows/System32 ./copy.exe --version >out 2>&1 ) ||
        die "exit code $?: $(cat "$dir/out")"
    grep -q "^iperf 3" "$dir/out" || die "unexpected output: $(cat "$dir/out")"
    # Whoever passes the exe on must include the licences, that of the MinGW-w64
    # runtime among them. An exe from "make install" has no licenses folder.
    local licenses=${exe%/*}/licenses
    [ -d "$licenses" ] || [ "$exe" = "$PWD/dist/windows-x86_64/iperf3.exe" ] || return 0
    [ -f "$licenses/crt/COPYING.MinGW-w64-runtime.txt" ] || die "no MinGW-w64 runtime licence in $licenses"
    # With authentication, OpenSSL is in the exe.
    ! grep -q authentication "$dir/out" || [ -n "$(ls "$licenses/openssl" 2>/dev/null)" ] || die "no OpenSSL licence in $licenses"
}

# loaded_dlls: add to $dir/modules the DLLs that a server and a client have loaded
# while a TCP and then a UDP test run, with authentication if the exe has it. The
# client resolves a name, so that the DLLs for that are loaded as well. Uses
# server_auth and client_auth.
loaded_dlls() {
    local options pid i
    for options in "" -u; do
        start_server -1 -B 127.0.0.1 "${server_auth[@]}"
        IPERF3_PASSWORD=luigi "$exe" -c localhost -4 -p $port -t 60 --forceflush $options "${client_auth[@]}" \
            >"$dir/client$options" 2>&1 &
        pid=$!
        for ((i = 0; i < 150; i++)); do
            grep -q "connected to" "$dir/client$options" && break
            sleep 0.1
        done
        grep -q "connected to" "$dir/client$options" || die "no test: $(tail -3 "$dir/client$options")"
        IPERF_PIDS=$(cat /proc/$server/winpid),$(cat /proc/$pid/winpid) \
            "$(cygpath -u "$SYSTEMROOT")/System32/WindowsPowerShell/v1.0/powershell.exe" -NoProfile -Command \
            '$ErrorActionPreference = "Stop"
             (Get-Process -Id ($env:IPERF_PIDS -split ",")).Modules.ModuleName' | tr -d '\r' >>"$dir/modules"
        [ ${PIPESTATUS[0]} = 0 ] || die "cannot list the loaded DLLs"
        kill $pid $server 2>/dev/null
        wait $pid $server 2>/dev/null
    done
}

# judge_load WINDOWS FOLDER SELF: whether iperf3 asked for one load of the false
# DLL SELF, from its stack on stdin: the module of each frame from the DLL
# outwards, "?" for code that belongs to no module, "cut" if the stack did not
# fit. The load is passed over, with status 0, only if
#   - a module outside the Windows folder and FOLDER is on the stack;
#   - no module in FOLDER is, SELF excepted, and none of the Windows folder but
#     ntdll, kernelbase and kernel32;
#   - the frame nearest to these loader functions belongs to a module;
#   - the stack is whole.
# Anything else, or anything in doubt, counts against iperf3. Prints the module
# of FOLDER or of Windows that asked, or else the first module from elsewhere.
judge_load() {
    local windows=${1,,} folder=${2,,} self=${3,,} frame nearest= asked= outside= doubt=
    while IFS= read -r frame; do
        case ${frame,,} in
            "$self" | "$windows\\system32\\ntdll.dll" | "$windows\\system32\\kernelbase.dll" | \
                "$windows\\system32\\kernel32.dll") continue ;;
            "$windows"\\* | "$folder"\\*) asked=${asked:-$frame} ;;
            [a-z]:\\*) outside=${outside:-$frame} ;;
            '?') ;;
            *) doubt=yes ;;
        esac
        nearest=${nearest:-$frame}
    done
    echo "${asked:-$outside}"
    [ -n "$outside" ] && [ -z "$asked$doubt" ] && [ "$nearest" != '?' ]
}

# expect_verdict STACK_NAME passed|counts MODULE FRAME...
expect_verdict() {
    local name=$1 expected="$2 $3" said
    shift 3
    if said=$(printf '%s\n' "$@" | judge_load 'C:\WINDOWS' 'C:\t\planted' 'C:\t\planted\DPAPI.DLL'); then
        said="passed $said"
    else
        said="counts $said"
    fi
    [ "$said" = "$expected" ] || die "the stack '$name': $said, not $expected"
}

# The rule of judge_load on stacks written down, so that it is tried whether or
# not this PC has software that hooks the loader.
judge_written_stacks() {
    local self='C:\t\planted\dpapi.dll' exe='C:\t\planted\control.exe'
    local ntdll='C:\WINDOWS\SYSTEM32\ntdll.dll' kernelbase='C:\WINDOWS\System32\KERNELBASE.dll'
    local kernel32='C:\WINDOWS\System32\KERNEL32.DLL' ws2_32='C:\WINDOWS\System32\WS2_32.dll'
    local hook='C:\Program Files\Security\hook64.dll' hook2='C:\Program Files\Security\other64.dll'
    # Seen on a PC with such software, names changed and repeats left out. It
    # ends in the code of the hook, which belongs to no module.
    expect_verdict 'injected code' passed "$hook" \
        "$self" "$self" "$ntdll" "$ntdll" "$kernelbase" "$hook" "$hook" "$hook2" '?'
    expect_verdict 'a load on a thread of injected code' passed "$hook" \
        "$self" "$ntdll" "$kernelbase" "$hook" "$kernel32" "$ntdll"
    expect_verdict 'a hook between the exe and the loader' counts "$exe" \
        "$self" "$ntdll" "$kernelbase" "$hook" "$exe" "$exe" "$kernel32" "$ntdll"
    expect_verdict 'a hook between ws2_32 and the loader, on a thread of Windows' counts "$ws2_32" \
        "$self" "$ntdll" "$kernelbase" "$hook" "$ws2_32" "$ntdll" "$kernel32" "$ntdll"
    expect_verdict 'cut at the limit' counts "$hook" \
        "$self" "$ntdll" "$kernelbase" "$hook" "$hook" cut
    expect_verdict 'no known module nearest to the loader' counts "$hook" \
        "$self" "$ntdll" "$kernelbase" '?' "$hook" "$kernel32" "$ntdll"
    expect_verdict 'loaded as the exe starts' counts '' \
        "$self" "$ntdll" "$ntdll"
}

# no_planted_dll_loaded WHEN: each false DLL leaves a file, with the stack of
# each load for judge_load. Software such as some antivirus products puts its own
# code into every program, and that code may load a DLL by name before iperf3
# runs. Such a load is noted and passed over. All others count against iperf3.
no_planted_dll_loaded() {
    local file name line stack windows folder module note found=
    windows=$(cygpath -w "$SYSTEMROOT")
    folder=$(cygpath -w "$dir/planted")
    for file in "$dir"/planted/*.loaded; do
        [ -e "$file" ] || continue
        name=${file##*/}
        name=${name%.loaded}
        # An empty file is a load whose stack could not be written.
        [ -s "$file" ] || found+=" $name"
        stack=
        # A last line without a newline is read too: its block was cut off.
        while IFS= read -r line || [ -n "$line" ]; do
            if [ "$line" != end ]; then
                stack+=$line$'\n'
                continue
            fi
            if module=$(printf %s "$stack" | judge_load "$windows" "$folder" "$folder\\$name"); then
                note="$name was loaded by $module, not by iperf3"
                [[ $'\n'$stack != *$'\n?\n' ]] || note+="; caller may be hidden"
                grep -qxF "$note" "$dir/note" 2>/dev/null || echo "$note" >>"$dir/note"
            else
                found+=" $name (by ${module:-an unknown caller}) [stack: ${stack//$'\n'/ | }end]"
            fi
            stack=
        done <"$file"
        [ -z "$stack" ] || found+=" $name (stack not written whole) [stack: ${stack//$'\n'/ | }]"
        rm "$file"
    done
    [ -z "$found" ] || die "$1: loaded from beside the exe:$found"
}

# from_outsider STACKS: whether outsider.dll is on a stack of a .loaded file, or
# a stack ends in "?": a hook may hide the caller there. A load of cryptbase.dll
# by the hook alone says nothing about outsider.dll's.
from_outsider() {
    local stacks=$'\n'${1,,}$'\n'
    [[ $stacks == *'\outsider.dll'$'\n'* || $stacks == *$'\n?\nend\n'* ]]
}

# What no_planted_dll_loaded and from_outsider make of files written down here:
# the parts of the case that need no false DLL.
judge_written_files() {
    local file self exe_frame said hook='C:\Program Files\Security\hook64.dll'
    mkdir "$dir/planted"
    file=$dir/planted/cryptbase.dll.loaded
    self=$(cygpath -w "$dir/planted/cryptbase.dll")
    exe_frame=$(cygpath -w "$dir/planted/control.exe")

    printf '%s' "$self" >"$file"
    said=$(no_planted_dll_loaded written) && die "a cut-off stack was passed over: $said"
    grep -qF 'cryptbase.dll (stack not written whole)' <<<"$said" || die "a cut-off stack: $said"
    printf '%s\n' "$self" "$hook" end >"$file"
    printf '%s' "$self" >>"$file"
    said=$(no_planted_dll_loaded written) && die "a cut-off second stack was passed over: $said"
    grep -qF 'cryptbase.dll (stack not written whole)' <<<"$said" || die "a cut-off second stack: $said"
    rm -f "$dir/note"

    printf '%s\n' "$self" "$exe_frame" end >"$file"
    said=$(no_planted_dll_loaded written) && die "a load by the exe was passed over: $said"
    grep -qF "cryptbase.dll (by $exe_frame) [stack: $self | $exe_frame | end]" <<<"$said" ||
        die "no stack in the failure: $said"
    printf '%s\n' "$self" "$hook" end >"$file"
    no_planted_dll_loaded written
    grep -qxF "cryptbase.dll was loaded by $hook, not by iperf3" "$dir/note" ||
        die "the note: $(cat "$dir/note")"
    rm "$dir/note"
    printf '%s\n' "$self" "$hook" '?' end >"$file"
    no_planted_dll_loaded written
    grep -qxF "cryptbase.dll was loaded by $hook, not by iperf3; caller may be hidden" "$dir/note" ||
        die "the note of a hidden caller: $(cat "$dir/note")"
    rm "$dir/note"
    rmdir "$dir/planted"

    from_outsider "$self"$'\n''C:\t\outsider.dll'$'\n'end || die "outsider.dll on the stack was not seen"
    from_outsider "$self"$'\n'"$hook"$'\n?\nend' || die "a hidden caller was not allowed for"
    ! from_outsider "$self"$'\n'"$hook"$'\n'end || die "a load by a hook alone was taken for outsider.dll's"
}

# run_control [ARG]: run planted_dll's control, and fail if it does not end.
run_control() {
    (cd "$dir" && timeout 30 planted/control.exe "$@")
    [ $? != 124 ] || die "the control (${1-no option}) did not end within 30 s"
}

# A DLL beside the exe must not be loaded, whether the exe imports it or it is
# looked for by name while the exe runs. Windows itself takes the KnownDLLs from
# System32, so the false ones have the names of all the others.
case_planted_dll() {
    judge_written_stacks
    judge_written_files
    command -v gcc >/dev/null || skip "no compiler to build the false DLLs"
    local reg known modules names name options code server_auth=() client_auth=()
    local dll_build control_build outsider_build said stack
    reg=$(cygpath -u "$SYSTEMROOT")/System32/reg.exe
    known=$("$reg" query 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\KnownDLLs' |
        tr -d '\r' | awk '$2 == "REG_SZ" { print tolower($3) }')
    grep -qx 'kernel32.dll' <<<"$known" || die "cannot read the KnownDLLs list"
    if "$exe" --version | grep -q authentication; then
        make_credentials
        server_auth=(--rsa-private-key-path="$dir/private.pem" --authorized-users-path="$dir/users.csv")
        client_auth=(--username=mario --rsa-public-key-path="$dir/public.pem")
    fi

    # One false DLL under all the names. It has every function that the exe
    # imports from them, or Windows would give up before running DllMain.
    cat >"$dir/planted.c" <<'END'
#include <windows.h>
#include <stdio.h>
#include <string.h>
#define FRAMES 62

/* DllMain runs under the loader lock, so one at a time, and no large frames. */
static char text[FRAMES * 3072 + 16];

void
planted_stub(void)
{
}

/* The module of each frame of the stack, from here outwards, a line each. */
static void
list_stack(void)
{
    static wchar_t path[1024];
    void *stack[FRAMES];
    HMODULE module;
    DWORD length;
    char *end = text;
    int frames, i;

    frames = CaptureStackBackTrace(0, FRAMES, stack, NULL);
    for (i = 0; i < frames; i++) {
        if (!GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR) stack[i], &module)) {
            strcpy(end, "?");
        } else {
            /* "!": a module whose path cannot be told. */
            length = GetModuleFileNameW(module, path, 1024);
            if (length == 0 || length >= 1024 ||
                !WideCharToMultiByte(CP_UTF8, 0, path, -1, end, 3072, NULL, NULL))
                strcpy(end, "!");
        }
        end += strlen(end);
        *end++ = '\n';
    }
    strcpy(end, frames == FRAMES ? "cut\nend\n" : "end\n");
}

BOOL WINAPI
DllMain(HINSTANCE dll, DWORD reason, LPVOID reserved)
{
    wchar_t path[MAX_PATH + 8];
    HANDLE file;
    DWORD written;

    (void) reserved;
    if (reason == DLL_PROCESS_ATTACH && GetModuleFileNameW(dll, path, MAX_PATH)) {
        wcscat(path, L".loaded");
        list_stack();
        file = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_ALWAYS, 0, NULL);
        WriteFile(file, text, strlen(text), &written, NULL);
        CloseHandle(file);
    }
    return TRUE;
}
END
    # SystemFunction036 is what the random numbers need from cryptbase.
    { echo EXPORTS
      { echo SystemFunction036
        objdump -p "$(windows_exe)" | awk -v known="$(echo $known)" '
            BEGIN { split(known, list, " "); for (i in list) skip[list[i]] = 1 }
            /DLL Name:/ { dll = tolower($3); wanted = !(dll in skip) && dll !~ /^api-ms-/; next }
            !NF { wanted = 0 }
            wanted && $1 != "vma:" { print $NF }'
      } | sed 's/$/=planted_stub/'
    } >"$dir/planted.def"
    mkdir "$dir/planted"
    # The linker cannot open a path with an accented letter, so gcc works inside
    # the folder, with short names, and keeps its own temporary files there.
    (cd "$dir" && TMPDIR=. exec gcc -shared -o planted.dll planted.c planted.def) &
    dll_build=$!

    # That these DLLs do get loaded by an exe that does nothing against it, and
    # that such a load counts, also with a module from elsewhere between the exe
    # and the loader, but not one on a thread of that module's own. outsider.dll
    # stands for the injected code. control.exe names it without a path, since
    # main() cannot be given every path.
    cat >"$dir/control.c" <<'END'
#include <windows.h>
#include <string.h>
int
main(int argc, char **argv)
{
    LPTHREAD_START_ROUTINE load;
    HANDLE thread;
    DWORD code = 1;

    if (argc < 2)
        return LoadLibraryA("cryptbase.dll") ? 0 : 1;
    load = (LPTHREAD_START_ROUTINE) GetProcAddress(LoadLibraryA(".\\outsider.dll"), "load");
    if (load == NULL)
        return 2;
    if (strcmp(argv[1], "call") == 0)
        return load(NULL);
    thread = CreateThread(NULL, 0, load, NULL, 0, NULL);
    if (thread == NULL)
        return 3;
    WaitForSingleObject(thread, INFINITE);
    GetExitCodeThread(thread, &code);
    return code;
}
END
    cat >"$dir/outsider.c" <<'END'
#include <windows.h>
__declspec(dllexport) DWORD WINAPI
load(LPVOID unused)
{
    (void) unused;
    return LoadLibraryA("cryptbase.dll") == NULL;
}
END
    (cd "$dir" && TMPDIR=. exec gcc -o planted/control.exe control.c) &
    control_build=$!
    (cd "$dir" && TMPDIR=. exec gcc -shared -o outsider.dll outsider.c) &
    outsider_build=$!

    loaded_dlls
    modules=$(cat "$dir/modules")
    grep -qix 'mswsock.dll' <<<"$modules" || die "incomplete list of loaded DLLs: $(echo $modules)"
    # cryptbase (for random numbers) and zlib1 (for OpenSSL) are looked for by
    # name; they are listed here so that they are tried on every PC.
    names=$( { echo "$modules"; printf '%s\n' cryptbase.dll zlib1.dll
            objdump -p "$(windows_exe)" | awk '/DLL Name:/ { print $3 }'; } |
        tr A-Z a-z | grep '\.dll$' | grep -v '^api-ms-' | sort -u | grep -vxF "$known")

    wait $dll_build || die "cannot build the false DLL"
    wait $control_build || die "cannot build the control"
    wait $outsider_build || die "cannot build the outside module"
    for name in $names; do cp "$dir/planted.dll" "$dir/planted/$name"; done

    for options in "" call; do
        run_control $options
        [ -e "$dir/planted/cryptbase.dll.loaded" ] || die "the control did not load the false DLL"
        stack=$(cat "$dir/planted/cryptbase.dll.loaded")
        said=$(no_planted_dll_loaded control) &&
            die "a load by the exe itself was passed over ($options): $(cat "$dir/note"); stack: $stack"
        grep -qiF "cryptbase.dll (by $(cygpath -w "$dir/planted/control.exe"))" <<<"$said" ||
            die "the control was not named as the caller ($options): $said; stack: $stack"
        rm -f "$dir"/planted/*.loaded "$dir/note"
    done
    run_control thread
    [ -e "$dir/planted/cryptbase.dll.loaded" ] || die "the outside module did not load the false DLL"
    stack=$(cat "$dir/planted/cryptbase.dll.loaded")
    said=$(no_planted_dll_loaded "a load by a module from elsewhere") || die "$said; stack: $stack"
    grep -qE '^cryptbase\.dll was loaded by .*, not by iperf3(; caller may be hidden)?$' "$dir/note" ||
        die "the outside module was not named: $(cat "$dir/note" 2>/dev/null)"
    from_outsider "$stack" ||
        die "the load passed over was not outsider.dll's: $(cat "$dir/note"); stack: $stack"
    rm "$dir/note"

    cp "$exe" "$dir/planted/copy.exe"
    exe=$dir/planted/copy.exe
    "$exe" --version >"$dir/out" 2>&1
    code=$?
    no_planted_dll_loaded --version
    [ $code = 0 ] || die "--version: exit code $code: $(cat "$dir/out")"
    for options in "" -u; do
        start_server -1 -B 127.0.0.1 "${server_auth[@]}"
        IPERF3_PASSWORD=luigi client 20 -c localhost -4 -t 1 $options "${client_auth[@]}"
        no_planted_dll_loaded "test ${options:-TCP}"
        [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json") $(cat "$dir/error")"
        received
        server_exits_ok
        no_planted_dll_loaded "test ${options:-TCP}"
    done
}

# What Windows shows as the properties of the file.
case_properties() {
    local version properties powershell
    version=$("$exe" --version | awk 'NR == 1 { print $2 }')
    powershell=$(cygpath -u "$SYSTEMROOT")/System32/WindowsPowerShell/v1.0/powershell.exe
    properties=$(IPERF_EXE=$(cygpath -w "$exe") "$powershell" -NoProfile -Command \
        '$v = (Get-Item -LiteralPath $env:IPERF_EXE).VersionInfo
         "name=$($v.ProductName)"; "file=$($v.FileVersion)"; "legal=$($v.LegalCopyright)"
         "number=$($v.FileMajorPart).$($v.FileMinorPart)"' | tr -d '\r')
    grep -qx 'name=iperf3' <<<"$properties" || die "wrong properties: $(echo $properties)"
    grep -q "^file=${version//./\\.}" <<<"$properties" || die "not version $version: $(echo $properties)"
    grep -q "^number=$(grep -oE '^[0-9]+\.[0-9]+' <<<"$version")\$" <<<"$properties" ||
        die "not version $version: $(echo $properties)"
    grep -q '^legal=.*Copyright' <<<"$properties" || die "no copyright: $(echo $properties)"
}

# --version names what the exe was built from.
case_version() {
    local out commit
    out=$("$exe" --version | tr -d '\r') || die "--version failed"
    if grep -q 'authentication' <<<"$out"; then
        grep -qE '^OpenSSL [0-9]+\.' <<<"$out" || die "no OpenSSL version: $out"
    fi
    # Only build.sh knows the commit, and only in a clone.
    [ -e .git ] && [ "$exe" = "$PWD/dist/windows-x86_64/iperf3.exe" ] || return 0
    commit=$(git describe --always) || die "git describe failed"
    grep -qxE "Git commit: $commit(-dirty)?" <<<"$out" || die "not commit $commit, run contrib/windows/build.sh again: $out"
}

# A relative path to the exe, to OLD_CLIENT or to BREAKER is taken from the folder
# that test.sh is run in, not from the root of the source. break_recv needs the
# helper and the unit test program beside it, and nothing from the network.
case_relative_paths() {
    need_breaker
    local script=$PWD/contrib/windows/test.sh
    mkdir "$dir/sub" && cp "$exe" "$dir/sub/copy.exe" &&
        cp "$breaker" "$dir/sub/t_win32_break.exe" &&
        cp "${breaker%_break.exe}.exe" "$dir/sub/t_win32.exe" || die "cannot copy the programs"
    (cd "$dir" && OLD_CLIENT=sub/copy.exe BREAKER=sub/t_win32_break.exe \
        timeout 120 bash "$script" sub/copy.exe version break_recv) >"$dir/out" 2>&1 ||
        die "$(cat "$dir/out")"
    grep -q "^PASS  version" "$dir/out" && grep -q "^PASS  break_recv" "$dir/out" || die "$(cat "$dir/out")"
    # The stop of the break_recv in there, which runs beside busier cases than
    # the one out here, and is the one that has been late.
    sed -n 's/^ *limit /in there, limit /p' "$dir/out" >>"$dir/times"
}

# A file name longer than the 260 characters that Windows allowed for long.
case_long_path() {
    local reg long name
    reg=$(cygpath -u "$SYSTEMROOT")/System32/reg.exe
    "$reg" query 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem' //v LongPathsEnabled 2>/dev/null |
        grep -q '0x1' || skip "LongPathsEnabled is 0"
    name=$(printf '%0100d' 0)
    long=$dir/$name/$name
    mkdir -p "$long"
    long=$(cygpath -m "$long")/$name
    [ ${#long} -gt 300 ] || die "path of only ${#long} characters"
    start_server
    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 --logfile "$long" >"$dir/out" 2>&1 ||
        die "exit code $?: $(tail -3 "$dir/out")"
    grep -q "iperf Done" "$long" || die "incomplete log"
}

# The exe and its symbols must not tell where it was built. The symbols are in a
# file of their own, which only build.sh makes.
case_no_local_paths() {
    local build=${breaker%/src/*} file address
    [ -f "$exe.debug" ] || [ "$exe" = "$PWD/dist/windows-x86_64/iperf3.exe" ] ||
        skip "not built by build.sh"
    # Without the build folder there is no path to look for.
    [ -d "$build" ] || skip "no build folder $build; after build.sh --build-dir DIR, set BREAKER"
    ! grep -qx 'debug=yes' "$build/.setup" 2>/dev/null ||
        skip "built with --debug, which keeps the paths for the debugger"
    [ -f "$exe.debug" ] || die "no iperf3.exe.debug beside the exe"
    for file in "$exe" "$exe.debug"; do
        ! grep -qaiF -e "$build" -e "$(cygpath -m "$build")" -e "$(cygpath -w "$build")" "$file" ||
            die "${file##*/} names the build folder"
    done
    objdump -h "$(windows_exe)" | grep -q gnu_debuglink || die "no debug link in the exe"
    ! objdump -h "$(windows_exe)" | grep -q debug_info || die "the exe still has its symbols"
    address=$(nm "$(windows_exe).debug" | awk '$3 == "main" { print $1; exit }')
    [ -n "$address" ] || die "no main in iperf3.exe.debug"
    addr2line -e "$(windows_exe).debug" "0x$address" | grep -qE 'main\.c:[0-9]+' ||
        die "no source line: $(addr2line -e "$(windows_exe).debug" "0x$address")"
}

needs_authentication() {
    "$exe" --version | grep -q authentication || skip "built without OpenSSL"
}

# Keys, and a user file with Windows line endings.
make_credentials() {
    openssl genrsa -out "$dir/private.pem" 2048 2>/dev/null &&
        openssl rsa -in "$dir/private.pem" -pubout -out "$dir/public.pem" 2>/dev/null || die "openssl failed"
    printf 'mario,%s\r\n' "$(printf '{mario}luigi' | sha256sum | cut -d' ' -f1)" >"$dir/users.csv"
    printf 'jürgen,%s\n' "$(printf '{jürgen}päßΩ' | sha256sum | cut -d' ' -f1)" >>"$dir/users.csv"
}

case_auth() {
    needs_authentication
    make_credentials
    # --debug=1 makes the server say why it refuses a login.
    start_server --rsa-private-key-path="$dir/private.pem" --authorized-users-path="$dir/users.csv" --debug=1
    local login="--username=mario --rsa-public-key-path=$dir/public.pem"
    IPERF3_PASSWORD=luigi client 20 -t 1 $login
    [ $code = 0 ] || die "right password refused: $(grep '"error"' "$dir/json")"
    received
    IPERF3_PASSWORD=wrong client 20 -t 1 $login
    [ $code != 0 ] || die "wrong password accepted"
    # Return code 3: the user or the password is wrong.
    wait_lines 1 "Authentication failed with return code 3 for user 'mario'"
    client 20 -t 1
    [ $code != 0 ] || die "a client without a password was accepted"
    # The server only hangs up on it, so make sure that the client got that far.
    grep -Eq '"error":.*(control socket has closed|unable to receive control message)' "$dir/json" ||
        die "without a password: $(grep '"error"' "$dir/json")"
    # The users file has UTF-8, like the ones made on Linux.
    IPERF3_PASSWORD="päßΩ" client 20 -t 1 --username="jürgen" --rsa-public-key-path="$dir/public.pem"
    [ $code = 0 ] || die "a password with accents was refused: $(grep '"error"' "$dir/json")"
    kill $server
}

# Without a console there is no way to ask for a password; it must not wait.
case_auth_no_console() {
    needs_authentication
    make_credentials
    limited 45 "$dir/out" "$exe" -c 127.0.0.1 -p 9 --username=mario --rsa-public-key-path="$dir/public.pem"
    [ $code != 0 ] || die "exit code $code"
    grep -q "password" "$dir/out" || die "unclear error: $(head -3 "$dir/out")"
}

# OpenSSL must not read a configuration file, because its default place is a
# folder that other users may be able to create. This one turns off all ciphers.
case_openssl_config() {
    needs_authentication
    make_credentials
    printf 'openssl_conf = a\n[a]\nproviders = b\n[b]\nnull = c\n[c]\nactivate = 1\n' >"$dir/openssl.cnf"
    export OPENSSL_CONF; OPENSSL_CONF=$(cygpath -m "$dir/openssl.cnf")
    start_server --rsa-private-key-path="$dir/private.pem" --authorized-users-path="$dir/users.csv"
    IPERF3_PASSWORD=luigi client 20 -t 1 --username=mario --rsa-public-key-path="$dir/public.pem"
    [ $code = 0 ] || die "the configuration file was used: $(cat "$dir/error") $(grep '"error"' "$dir/json")"
}

# What a case says when its program does not end: a server never does.
case_time_limit() {
    local try
    for try in 1 2 3 4 5; do            # another port if this one is taken
        port=$((20000 + (RANDOM * 32768 + RANDOM) % 25000))
        (limited 10 "$dir/out" "$exe" -s -B 127.0.0.1 -p $port --forceflush) >"$dir/state" || break
        ! grep -q "Server listening" "$dir/out" || die "no failure for a server that never ends"
    done
    grep -q "still running after 10 s" "$dir/state" && grep -q "s of CPU time" "$dir/state" &&
        grep -q "^thread [0-9]*: Wait " "$dir/state" &&
        grep "^modules:" "$dir/state" | grep -qiF " ${exe##*/}" &&
        grep -q "Server listening" "$dir/state" || die "too little: $(cat "$dir/state" "$dir/out")"
}

# ------------------------------------------------------------------ files

# The size of a file over 2 GiB must not be lost, or only 10 s of it is sent.
case_big_file() {
    truncate -s 3221225472 "$dir/big"
    start_server
    local client
    "$exe" -c 127.0.0.1 -p $port --json-stream --forceflush -b 100M -F "$dir/big" >"$dir/json" 2>&1 &
    client=$!
    wait_for_text 45 '"test_start"' "$dir/json" $client
    kill $client 2>/dev/null
    wait $client 2>/dev/null
    rm "$dir/big"
    grep -q '"bytes":3221225472' "$dir/json" || die "wrong size: $(grep -o '"test_start".*' "$dir/json" | head -c 300)"
}

# Windows text mode would change line endings and stop at the 0x1A byte.
case_file() {
    { printf 'one\ntwo\r\nthree\032four\n'; head -c 3145728 /dev/urandom; printf '\032\r\n\nend\n'; } >"$dir/sent"
    start_server -1 -F "$dir/got"
    client 40 -F "$dir/sent"
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    server_exits_ok
    # Without -n, iperf3 stops at the end of the file.
    cmp "$dir/sent" "$dir/got" ||
        die "the files differ: sent $(stat -c %s "$dir/sent") bytes, got $(stat -c %s "$dir/got"); $(sums)"
}

# The same many times over, beside a test that keeps every processor busy: how
# often the server's file lacks its end. It measures a race, so it is only run
# by name. It sends files for as long as the busy test runs, which is well
# within the limit of a case, and at most REPEAT of them (50).
case_file_end() {
    local i short=0 lacks= busy
    { head -c 393216 /dev/urandom; printf 'the end of the file, 28 b\n\n\n'; } >"$dir/sent"
    server_out=$dir/busy start_server
    "$exe" -c 127.0.0.1 -p $port -P 4 --bidir -t 140 >/dev/null 2>&1 &
    busy=$!
    for ((i = 0; i < ${REPEAT:-50}; i++)); do
        kill -0 $busy 2>/dev/null || break
        rm -f "$dir/got"
        start_server -1 -F "$dir/got"
        client 40 -F "$dir/sent"
        [ $code = 0 ] || die "file $i: client exit code $code: $(grep '"error"' "$dir/json")"
        server_exits_ok
        cmp -s "$dir/sent" "$dir/got" && continue
        short=$((short + 1))
        lacks+=" $(($(stat -c %s "$dir/sent") - $(stat -c %s "$dir/got")))"
    done
    [ $i -gt 0 ] || die "the test that keeps the processors busy ended before any file was sent"
    [ $short = 0 ] || die "$short of $i files differ; bytes missing:$lacks"
    echo "none of $i files differs" >"$dir/note"
}

# pidfile_kept RUNNING SECOND: while the server of the exe RUNNING listens, one of
# SECOND with the same -I file and port says so, and leaves the file alone.
pidfile_kept() {
    server_exe=$1 start_server -B 127.0.0.1 -I "$dir/kept"
    local pid; pid=$(cat "$dir/kept")
    timeout 45 "$2" -s -1 -B 127.0.0.1 -p $port -I "$dir/kept" >"$dir/second" 2>&1
    local code=$?
    [ "$(cat "$dir/kept" 2>/dev/null)" = "$pid" ] ||
        die "${2##*/} lost the PID file of ${1##*/}: $(cat "$dir/second")"
    [ $code != 0 ] && [ $code != 124 ] && grep -q "Another instance" "$dir/second" ||
        die "${2##*/} beside ${1##*/}: exit code $code: $(cat "$dir/second")"
    kill $server
    wait $server 2>/dev/null || :       # it was killed
    rm "$dir/kept"
}

case_pidfile() {
    printf 9999996 >"$dir/pid"                  # no such process: must be replaced
    start_server -1 -I "$dir/pid"
    [ "$(cat "$dir/pid")" != 9999996 ] || die "an old PID file was not replaced"
    timeout 45 "$exe" -s -1 -p $((port + 1)) -I "$dir/pid" >"$dir/second" 2>&1
    local code=$?
    [ $code != 0 ] && [ $code != 124 ] || die "second server with the same PID file: exit code $code"
    grep -q "Another instance" "$dir/second" || die "unclear error: $(cat "$dir/second")"
    client 15 -t 1
    [ $code = 0 ] || die "client exit code $code"
    server_exits_ok
    [ ! -e "$dir/pid" ] || die "the PID file was not removed"

    # Windows soon gives a PID to another program. A copy of iperf3 under
    # another name stands for that one.
    cp "$exe" "$dir/another-program.exe"
    server_exe=$dir/another-program.exe server_out=$dir/another start_server -B 127.0.0.1
    local other=$server
    cat /proc/$other/winpid >"$dir/pid"
    start_server -1 -I "$dir/pid"
    [ "$(cat "$dir/pid")" != "$(cat /proc/$other/winpid)" ] || die "the PID file was not replaced"
    kill $other
    wait $other 2>/dev/null || :        # it was killed
    client 15 -t 1
    [ $code = 0 ] || die "client exit code $code"
    server_exits_ok

    # A PID file is never written through a link: here a junction, which needs
    # no right that others lack.
    echo precious >"$dir/victim"
    MSYS2_ARG_CONV_EXCL='*' "$SYSTEMROOT/System32/cmd.exe" /c mklink /J "$(cygpath -w "$dir")\link" "$(cygpath -w "$dir")\victim" \
        >/dev/null || die "cannot make a junction"
    timeout 45 "$exe" -s -1 -B 127.0.0.1 -p $port -I "$(cygpath -m "$dir")/link" >"$dir/link_out" 2>&1
    code=$?
    [ $code != 0 ] && [ $code != 124 ] && grep -q "PID file.*symbolic link" "$dir/link_out" ||
        die "a link as PID file: exit code $code: $(cat "$dir/link_out")"
    [ "$(cat "$dir/victim")" = precious ] || die "a link as PID file: what it points to was changed"

    # A copy whose name starts with iperf3 is iperf3 too, whichever of the two
    # runs first.
    cp "$exe" "$dir/iperf3.exe"
    cp "$exe" "$dir/iperf3-old.exe"
    pidfile_kept "$dir/iperf3.exe" "$dir/iperf3-old.exe"
    pidfile_kept "$dir/iperf3-old.exe" "$dir/iperf3.exe"
}

# -D. A background server is no job of the shell, so each case stops its own, by
# the PIDs that its -I files had. Call this first in such a case.
# The PIDs stay in the shell: an interrupted run may delete $tmp first.
daemon_case() {
    pidfiles=()
    daemons=()
    trap 'stop_daemons; kill $(jobs -p) 2>/dev/null' EXIT
}

# note_daemon FILE: remember the server in this -I file, and set $daemon_pid
note_daemon() {
    pidfiles+=("$1")
    daemon_pid=$(cat "$1" 2>/dev/null)
    [ -z "$daemon_pid" ] || daemons+=("$daemon_pid")
}

# Only an exe of the same name is ended, in case Windows has used a PID again.
stop_daemons() {
    local file pid
    for file in "${pidfiles[@]}"; do note_daemon "$file"; done
    for pid in "${daemons[@]}"; do
        taskkill //F //PID "$pid" //FI "IMAGENAME eq ${exe##*/}" >/dev/null 2>&1
    done
}

running() { tasklist //FI "PID eq $1" //NH 2>/dev/null | grep -qw "$1"; }

# gone_within SECONDS PID
gone_within() {
    local end=$((SECONDS + $1))
    while running $2; do
        [ $SECONDS -le $end ] || die "process $2 still runs after $1 s"
        sleep 0.1
    done
}

# start_daemon PIDFILE LOG [options]: start a background server on a free port
start_daemon() {
    local pidfile=$1 log=$2 try code; shift 2
    for try in 1 2 3 4 5; do
        port=$((20000 + (RANDOM * 32768 + RANDOM) % 25000))
        # cat ends only when nothing holds the pipe: the server must not.
        timeout 45 "$exe" -s -D -B 127.0.0.1 -p $port -I "$pidfile" --logfile "$log" "$@" 2>&1 |
            timeout 50 cat >"$dir/start"
        local codes=("${PIPESTATUS[@]}")
        code=${codes[0]}
        note_daemon "$pidfile"
        [ "${codes[1]}" != 124 ] || die "the background server holds the output of -D"
        [ $code != 124 ] || die "-D did not return within 45 s"
        if [ $code = 0 ]; then
            [ -n "$daemon_pid" ] || die "no PID in $pidfile"
            return
        fi
        grep -qi "in use" "$dir/start" || break
    done
    die "-D: exit code $code: $(cat "$dir/start")"
}

close_daemon() { taskkill //PID $daemon_pid >"$dir/kill" 2>&1 || die "taskkill: $(cat "$dir/kill")"; }

# daemon_ended PIDFILE LOG: it has ended cleanly after close_daemon
daemon_ended() {
    gone_within 5 $daemon_pid
    [ ! -e "$1" ] || die "the PID file was not removed"
    grep -q "interrupt - the server has terminated" "$2" || die "the log: $(tail -3 "$2")"
}

case_daemon() {
    daemon_case
    start_daemon "$dir/pid" "$dir/log"
    client 15 -t 1
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    received
    running $daemon_pid || die "the server has ended"
    close_daemon
    daemon_ended "$dir/pid" "$dir/log"
}

case_daemon_during_test() {
    daemon_case
    start_daemon "$dir/pid" "$dir/log"
    timeout 40 "$exe" -c 127.0.0.1 -p $port -t 20 --forceflush >"$dir/out" 2>&1 &
    local client_job=$! i start
    wait_for_text 45 " sec " "$dir/out" $client_job
    grep -q " sec " "$dir/out" || die "the test did not start: $(tail -3 "$dir/out")"
    close_daemon
    # From when taskkill returns: on a busy computer it alone can take seconds.
    start=$SECONDS
    wait $client_job
    local code=$?
    [ $code != 124 ] && [ $((SECONDS - start)) -le 5 ] || die "the client took $((SECONDS - start)) s to stop"
    grep -q "the server has terminated" "$dir/out" || die "unclear error: $(tail -3 "$dir/out")"
    daemon_ended "$dir/pid" "$dir/log"
}

# With -J the log of -D is JSON: of a test that ends, and of one that taskkill
# ends.
case_daemon_json() {
    local python; python=${PYTHON:-$(command -v python || command -v python3)}
    [ -n "$python" ] || skip "python not found"
    daemon_case
    start_daemon "$dir/pid" "$dir/log" -J
    client 15 -t 1
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    # The server may still be busy with that test, and says so.
    local client_job i try
    for try in 1 2 3; do
        timeout 40 "$exe" -c 127.0.0.1 -p $port -t 20 --forceflush >"$dir/out" 2>&1 &
        client_job=$!
        for ((i = 0; i < 450; i++)); do
            ! grep -q " sec " "$dir/out" && kill -0 $client_job 2>/dev/null || break
            sleep 0.1
        done
        ! grep -q " sec " "$dir/out" || break
        [ $try != 3 ] || die "the test did not start: $(tail -3 "$dir/out")"
        wait $client_job
        sleep 1
    done
    close_daemon
    wait $client_job
    [ $? != 124 ] || die "the client did not stop: $(tail -3 "$dir/out")"
    daemon_ended "$dir/pid" "$dir/log"
    "$python" -c 'import json, sys
rest, tests = sys.stdin.read().strip(), []
while rest:
    test, end = json.JSONDecoder().raw_decode(rest)
    tests.append(test)
    rest = rest[end:].strip()
assert len(tests) >= 2, tests       # more if a try above came too late
ended, killed = tests[0], tests[-1]
assert "error" not in ended and ended["end"]["sum_received"]["bytes"] > 0, ended
assert "the server has terminated" in killed["error"], killed' <"$dir/log" 2>"$dir/python" ||
        die "the log: $(tail -c 600 "$dir/python") $(head -c 600 "$dir/log")"
}

# The same when the user signs out, which taskkill cannot do. t_win32 sends the
# message to the window of the server that this case started.
case_daemon_end_session() {
    need_breaker
    daemon_case
    start_daemon "$dir/pid" "$dir/log"
    timeout 40 "$exe" -c 127.0.0.1 -p $port -t 20 --forceflush >"$dir/out" 2>&1 &
    local client_job=$! i start
    wait_for_text 45 " sec " "$dir/out" $client_job
    grep -q " sec " "$dir/out" || die "the test did not start: $(tail -3 "$dir/out")"
    timeout 20 "${breaker%_break.exe}.exe" end-session $daemon_pid >"$dir/kill" 2>&1 ||
        die "end-session: $(cat "$dir/kill")"
    start=$SECONDS
    wait $client_job
    local code=$?
    [ $code != 124 ] && [ $((SECONDS - start)) -le 5 ] || die "the client took $((SECONDS - start)) s to stop"
    grep -q "the server has terminated" "$dir/out" || die "the client was not told: $(tail -3 "$dir/out")"
    daemon_ended "$dir/pid" "$dir/log"
}

# second_fails REASON [options]: a second -D must say why, and exit with 1
second_fails() {
    local reason=$1; shift
    timeout 45 "$exe" -s -D -B 127.0.0.1 "$@" 2>&1 | timeout 50 cat >"$dir/second"
    local code=${PIPESTATUS[0]}
    [ $code = 1 ] || die "'$*': exit code $code: $(cat "$dir/second")"
    grep -qi "$reason" "$dir/second" || die "'$*': unclear error: $(cat "$dir/second")"
}

case_daemon_twice() {
    daemon_case
    pidfiles+=("$dir/other")
    start_daemon "$dir/pid" "$dir/log"
    local first=$daemon_pid
    second_fails "Another instance" -p $((port + 1)) -I "$dir/pid" --logfile "$dir/log2"
    second_fails "Another instance" -p $((port + 1)) -I "$dir/pid"
    note_daemon "$dir/pid"
    [ "$daemon_pid" = "$first" ] || die "the first server's PID file changed: '$daemon_pid'"
    local options
    for options in "" "--logfile $dir/log2" "-J --logfile $dir/log3" "-J"; do
        second_fails "in use" -p $port -I "$dir/other" $options
        [ ! -e "$dir/other" ] || die "'$options': the failed server left its PID file"
        [ "$(cat "$dir/pid")" = "$first" ] || die "'$options': the first server's PID file changed"
    done
    grep -qi "in use" "$dir/log2" || die "the reason is not in the log: $(cat "$dir/log2")"
    client 15 -t 1
    [ $code = 0 ] || die "the first server does not answer: $(grep '"error"' "$dir/json")"
    close_daemon
    daemon_ended "$dir/pid" "$dir/log"
}

# Relative names, spaces, and -1: a server that ends by itself leaves no process.
case_daemon_relative() {
    daemon_case
    mkdir "$dir/a folder"
    cd "$dir/a folder" || die "no folder"
    start_daemon "the pid" "the log" -1
    [ -f "$dir/a folder/the pid" ] && [ -f "$dir/a folder/the log" ] || die "files elsewhere: $(ls)"
    client 15 -t 1
    [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
    gone_within 10 $daemon_pid
    [ ! -e "the pid" ] || die "the PID file was not removed"
}

case_daemon_bad_log() {
    daemon_case
    pidfiles+=("$dir/pid")
    second_fails "log file" -p $((20000 + RANDOM % 25000)) -I "$dir/pid" --logfile "$dir/no folder/log"
    [ ! -e "$dir/pid" ] || die "the failed server left its PID file"
}

# windows_pids FILE: the PIDs of the processes that run this file, in a folder of
# $tmp. ps names every program with its path.
windows_pids() {
    ps -W | tr '\\' / | grep -F "/${1#"${tmp%/*}/"}" | sed 's/^[A-Z]/ /' | awk '{ print $4 }'
}

# Ctrl+C while -D waits. t_win32 stands in for a server that never gets ready.
# The first process prints nothing until it ends, so the event is sent once the
# background process is there: the first one has its handler by then. A copy of
# t_win32 tells the two processes of this case from all others.
case_daemon_break() {
    need_breaker
    local copy=$dir/t_win32.exe job i pids= pid started
    cp "${breaker%_break.exe}.exe" "$copy"
    BREAK_AFTER=$(cygpath -m "$dir/go") timeout 60 "$breaker" 500 "$copy" daemon-never-ready >"$dir/out" 2>&1 &
    job=$!
    for ((i = 0; i < 300; i++)); do
        pids=$(windows_pids "$copy")
        [ $(wc -w <<<"$pids") -lt 2 ] || break
        kill -0 $job 2>/dev/null || break
        sleep 0.1
    done
    touch "$dir/go"
    wait $job
    local code=$?
    started=$(wc -w <<<"$pids")
    pids=$(windows_pids "$copy")
    if [ -n "$pids" ]; then
        for pid in $pids; do
            taskkill //F //PID $pid //FI "IMAGENAME eq t_win32.exe" >/dev/null 2>&1
        done
        die "the background process still runs: $(cat "$dir/out")"
    fi
    [ $started = 2 ] || die "no background process (exit code $code): $(cat "$dir/out")"
    [ $code = 1 ] || die "exit code $code: $(cat "$dir/out")"
    grep -q "the background server was stopped" "$dir/out" || die "no message: $(cat "$dir/out")"
    stopped_within 1500 "$dir/out"
}

case_json() {
    local python; python=${PYTHON:-$(command -v python || command -v python3)}
    [ -n "$python" ] || skip "python not found"
    simple 15 -t 1
    "$python" -c 'import json, sys
j = json.load(sys.stdin)
assert j["start"]["system_info"].startswith("Windows "), j["start"]["system_info"]
assert "error" not in j
c = j["end"]["cpu_utilization_percent"]
assert 0 < c["host_total"] and 0 < c["remote_total"], c' <"$dir/json" || die "bad JSON"
}

case_logfile() {
    start_server
    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 --logfile "$dir/log" --timestamps >"$dir/out" 2>&1 || die "exit code $?"
    grep -q "iperf Done" "$dir/log" || die "incomplete log: $(tail -3 "$dir/log")"
    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 --get-server-output >"$dir/out" 2>&1 || die "--get-server-output: exit code $?"
    grep -q "Server output:" "$dir/out" || die "no server output"
}

# The time in the results is UTC, and must be labelled so.
case_time_label() {
    start_server
    TZ=EST5EDT client 15 -t 1
    [ $code = 0 ] || die "client exit code $code"
    grep -q '"time":.* GMT"' "$dir/json" || die "wrong time zone: $(grep '"time":' "$dir/json" | head -1)"
}

# Text and file names in any language, and valid UTF-8 in the results.
case_unicode() {
    start_server
    printf data >"$dir/é–Ω.bin"
    client 15 -T "é–Ω" -F "$dir/é–Ω.bin"
    [ $code = 0 ] || die "client exit code $code: $(grep -a '"error"' "$dir/json")"
    grep -q '"title":.*"é–Ω"' "$dir/json" || die "the title changed: $(grep -a '"title"' "$dir/json" | od -c | head -3)"
    grep -q 'filename.*é–Ω.bin' "$dir/json" || die "the file name changed"
}

# Formats that the C library of Windows does not know.
case_timestamps() {
    start_server
    timeout 45 "$exe" -c 127.0.0.1 -p $port -t 1 --timestamps='%s %k|%T.%N|' >"$dir/out" 2>&1 || die "exit code $?"
    grep -qE '^[0-9]{10} [ 12][0-9]\|[0-9:]{8}\.%N\|iperf Done' "$dir/out" || die "wrong prefix: $(tail -2 "$dir/out")"
}

# Connections that stay open must not hold up the end of a test. A busy computer
# can be late as well, so one good try out of three is enough.
case_held_connections() {
    local try ms holder held i nap log finished why
    mkfifo "$dir/nap"
    for try in 1 2 3; do
        # A new server each time: it may have taken one of the last try's
        # connections for a client.
        start_server
        rm -f "$dir/held"
        ( # Not before the client has its stream: a held connection would be
          # taken for the client, or stall its setup. The wait starts no
          # process: a busy computer takes too long for that in a 3 s test.
          exec {nap}<>"$dir/nap"
          for ((i = 0; i < 600; i++)); do
              mapfile -t log <"$dir/server"
              [[ ${log[*]} != *" connected to "* ]] || break
              read -r -t 0.05 -u $nap _
          done
          for ((i = 0; i < 150; i++)); do
              exec {held}<>/dev/tcp/127.0.0.1/$port && [ ! -e "$dir/held" ] &&
                  echo $EPOCHREALTIME >"$dir/held"
              sleep 0.05
          done
          read -r -t 60 -u $nap _ ) 2>/dev/null &
        holder=$!
        client 30 -t 5 -b 100M
        # The client writes its JSON when the test ends; it can take long to
        # exit after that.
        finished=$(date -r "$dir/json" +%s.%N)
        kill $holder 2>/dev/null
        wait $holder 2>/dev/null
        [ $code = 0 ] || die "client exit code $code: $(grep '"error"' "$dir/json")"
        kill $server
        wait $server 2>/dev/null
        ms=$(test_ms)
        # A busy computer can start to hold only as the test ends, which would
        # show nothing.
        if ! awk -v held="$(cat "$dir/held" 2>/dev/null)" -v finished=$finished \
                'BEGIN { exit !(held != "" && finished - held > 1) }'; then
            why="no connection was held during the test"
        elif [ "$ms" -lt 5300 ]; then
            return
        else
            why="the server says that a 5 s test took $ms ms"
        fi
        sleep 1
    done
    die "$why"
}

# A case that never ends, to try the limit of a case with. Only run by name.
case_never_ends() {
    mkfifo "$dir/nap"
    exec {nap}<>"$dir/nap"
    sleep 300 &
    [ -z "${NEVER_ENDS_PID-}" ] || echo $! >"$NEVER_ENDS_PID"
    echo "a line in a file of the case" >"$dir/log"
    echo "waiting for ever"
    read -r -u $nap _
}

# A case that does not end is stopped with what it started and named, the
# other cases still run, and the run fails.
case_case_limit() {
    local out code i
    # 45 s: the case beside it must end within the same limit on a busy computer.
    # As a job, so that it is stopped with this case.
    CASE_LIMIT=45 NEVER_ENDS_PID="$dir/pid" OLD_CLIENT="$old_client" BREAKER="$breaker" \
        timeout 150 "$PWD/contrib/windows/test.sh" "$exe" never_ends version >"$dir/out" 2>&1 &
    wait $!
    code=$?
    out=$(cat "$dir/out")
    [ $code != 124 ] || die "a case that never ends is not stopped: $out"
    [ $code = 1 ] || die "exit code $code: $out"
    [[ $out == *"FAIL  never_ends: did not end within 45 s (shell "*"); it had written: waiting for ever"* ]] ||
        die "the case that never ends is not named: $out"
    [[ $out == *"a line in a file of the case"* ]] || die "the files of the case are not shown: $out"
    [[ $out == *"the processes then:"*"sleep 300"* ]] || die "the processes are not listed: $out"
    [[ $out == *"PASS  version"* ]] || die "the other case did not pass: $out"
    [ -s "$dir/pid" ] || die "the case did not get as far as its program: $out"
    # It was told to end just now.
    for ((i = 0; i < 50; i++)); do
        kill -0 "$(<"$dir/pid")" 2>/dev/null || return 0
        read -r -t 0.1 -u $tick _
    done
    die "the program of the stopped case still runs: $out"
}

# ----------------------------------------------------------------- runner

together="tcp tcp6 tcp_reverse tcp_bidir tcp_options tcp_stats congestion snd_timeout udp udp6 udp_reverse udp_multi udp_buffer
          udp_one_after_many udp_after_failure udp_stray udp_timeout setup_timeout gsro
          slow_rate bytes limit_ends blocks affinity repeat port_in_use unsupported server_warns refused busy busy_at_end held_connections tos connect_timeout
          json_stream break_recv openssl_config big_file
          mss bind_dev time_label unicode timestamps
          break_idle_server break_client break_server break_connecting
          imports standalone planted_dll properties version relative_paths long_path no_local_paths
          auth auth_no_console time_limit file pidfile json logfile case_limit
          daemon daemon_json daemon_during_test daemon_end_session daemon_twice daemon_relative daemon_bad_log daemon_break"
alone="tcp_128 udp_128 bidir_64 bytes_paced rate ends_on_time intervals"
if [ $# -gt 0 ]; then
    together=$*
    alone=
elif [ -z "${CI-}" ]; then
    # planted_dll writes false DLLs, which security software may object to.
    together=${together/ planted_dll/}
    echo "SKIP  planted_dll: it writes false DLLs, which security software may object to;" \
        "to run it: contrib/windows/test.sh planted_dll"
fi

# A case that never ends would show only as the time limit of the whole run,
# without its name. In seconds; the slowest case takes under a minute here, and
# two stops after one another still fit the 10 minutes GitHub gives the run.
case_limit=${CASE_LIMIT:-180}

# stop_case NAME PID: the case has not ended. Name it before anything else,
# and with builtins only: a program that is started could hang as the case did.
stop_case() {
    local said= file i
    : >"$tmp/failed"
    : >"$dir/stopped"
    IFS= read -r -d '' said <"$dir/why"
    said=${said%$'\n'}
    echo "FAIL  $1: did not end within $case_limit s (shell $2); it had written: $said"
    for file in "$dir"/*; do
        [ -f "$file" ] && [ -s "$file" ] || continue
        case ${file##*/} in why | stopped | note | times | trace) continue ;; esac
        echo "      the end of ${file##*/}:"
        tail -c 2000 "$file" | tail -n 5 | cut -c 1-300 | sed 's/^/        /'
    done
    echo "      its last steps, each with the time it began:"
    last_steps 25
    echo "      the processes then:"
    ps -ef 2>&1 | sed 's/^/      /'
    # A shell that waits in Windows for a program it is starting has no child
    # that ps lists, and takes no signal.
    echo "      the shell in Windows:"
    if IFS= read -r file <"/proc/$2/winpid"; then
        windows_state "$file" | sed 's/^/        /'
    else
        echo "        it has no Windows process any more"
    fi 2>/dev/null
    # Its EXIT trap stops what it started; give that 10 s.
    kill "$2" 2>/dev/null
    for ((i = 0; i < 100; i++)); do
        kill -0 "$2" 2>/dev/null || break
        read -r -t 0.1 -u $tick _
    done
    kill -9 "$2" 2>/dev/null
}

# last_steps COUNT: the end of the list of commands that the case has run
last_steps() {
    tail -c 20000 "$dir/trace" 2>/dev/null | tail -n $1 | cut -c 1-240 | sed 's/^/        /'
}

run() {
    local pid code begun=$SECONDS from=${EPOCHREALTIME//[!0-9]/} took
    dir=$tmp/$1
    mkdir "$dir"
    # Whatever a case leaves running, such as its server, stops with it. Each
    # command it runs goes to a file with the time: the end of that file says
    # where a case that failed or never ended was, and how long each step took.
    ( trap 'kill $(jobs -p) 2>/dev/null' EXIT
      exec {BASH_XTRACEFD}>"$dir/trace"
      PS4='+ $EPOCHREALTIME '
      set -x
      "case_$1" ) >"$dir/why" 2>&1 &
    pid=$!
    # Only builtins in this loop: it starts no program that could hang itself.
    while kill -0 $pid 2>/dev/null; do
        if [ $((SECONDS - begun)) -ge "$case_limit" ]; then
            stop_case "$1" $pid
            break
        fi
        read -r -t 0.1 -u $tick _
    done
    if kill -0 $pid 2>/dev/null; then
        # Not to be stopped: do not wait for it, the other cases must still run.
        echo "      shell $pid of $1 could not be stopped"
        return
    fi
    wait $pid
    code=$?
    # How long the case took, in tenths of a second: with the time of the line
    # in the log of a run, that says which cases ran beside it.
    took=$(((${EPOCHREALTIME//[!0-9]/} - from) / 100000))
    took="$((took / 10)).$((took % 10)) s"
    if [ -e "$dir/stopped" ]; then
        :       # stop_case has said so
    elif [ $code = 0 ]; then
        echo "PASS  $1  ($took)"
    elif [ $code = 77 ]; then
        echo "SKIP  $1: $(cat "$dir/why")"
    else
        echo "FAIL  $1: $(cat "$dir/why")"
        echo "      after $took; its last steps, each with the time it began:"
        last_steps 15
        touch "$tmp/failed"
    fi
    [ ! -s "$dir/times" ] || sed 's/^/      /' "$dir/times"
    [ ! -s "$dir/note" ] || sed 's/^/      /' "$dir/note"
}

# What the run has to work with, to compare one run with another.
echo "test.sh: $(nproc) processors, $(awk -F': *' '/^model name/ { print $2; exit }' /proc/cpuinfo)," \
    "MSYS2 runtime $(uname -r)"

for name in $together; do
    while [ "$(jobs -rp | wc -l)" -ge $jobs_at_once ]; do wait -n; done
    run "$name" &
done
wait
for name in $alone; do run "$name"; done

[ ! -e "$tmp/failed" ]
