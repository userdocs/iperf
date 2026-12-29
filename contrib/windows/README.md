# iperf3 for Windows, built natively

This builds iperf3 as a single `iperf3.exe` that uses Winsock directly. It needs
no Cygwin or MSYS2 files to run: OpenSSL and the compiler's libraries are linked
in, and it uses only DLLs that are part of Windows.

It needs 64-bit Windows 10 version 1809 or later, or Windows Server 2019 or later.

## Build

1. Install [MSYS2](https://www.msys2.org/).
2. Open the **MSYS2 UCRT64** shell (not MSYS or MINGW64) and install the tools:

   ```bash
   pacman -S --needed git make autoconf automake libtool \
       mingw-w64-ucrt-x86_64-{gcc,pkgconf,openssl}
   ```

3. In the iperf3 folder, a Git clone or a downloaded archive, run:

   ```bash
   contrib/windows/build.sh --check    # build, and run the unit tests
   ```

   Or build from PowerShell, without opening the MSYS2 shell:

   ```powershell
   powershell -ExecutionPolicy Bypass -File contrib\windows\build.ps1 --check
   ```

   `build.ps1` takes the options below. It looks for MSYS2 in `C:\msys64`; if it
   is somewhere else, add `-Msys2Root DIR`.

4. Test the exe over loopback, in
   [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)
   (`pwsh`, 7.4 or newer), not in the MSYS2 shell:

   ```powershell
   pwsh -ExecutionPolicy Bypass -File contrib\windows\test.ps1
   ```

The tests run on Windows itself. They use MSYS2 only for the tools that look into
the exe, and take `-Msys2Root DIR` like `build.ps1`. Names of cases after the
options run only those: `test.ps1 tcp udp`. Each case runs in a PowerShell of its
own, and Windows ends whatever it leaves running. `test.ps1` leaves out its case
`planted_dll`, which writes false DLLs that security software may object to, unless
`CI` is set, as on GitHub; to run it, name it: `test.ps1 planted_dll`.

The result is `dist/windows-x86_64/iperf3.exe`. If you pass it on, include the
`licenses` folder next to it: it has the licences of iperf3, the MinGW-w64
runtime, its thread library and OpenSSL. The first build takes a few
minutes, mostly for `configure`; later ones rebuild only what changed.

`iperf3.exe.debug` beside the exe has its symbols, for a debugger; the exe runs
without it. `--version` names the OpenSSL version and, when built from a clone,
the Git commit. iperf3 loads its DLLs from `System32` only, not from its own
folder, the current folder or `PATH`; software that puts its own code into every
program, such as some antivirus products, may still load a DLL from the exe's
folder. The exe takes file names longer than 260 characters if Windows has long
paths enabled. An exe built without `build.sh` keeps its symbols
and does not name the commit.

| Option of `build.sh` | Effect |
|---|---|
| `--check` | Also run the unit tests |
| `--clean` | Start again from an empty build folder |
| `--no-openssl` | Build without OpenSSL, and so without authentication |
| `--debug` | Build for a debugger (`CFLAGS='-g -O0'`) |
| `--target NAME` | Build only this `make` target in `src/`; not with `--check` or `--dist-dir` |
| `--build-dir DIR` | Build in this folder instead of `build-windows/` |
| `--dist-dir DIR` | Put the result in this folder instead of `dist/windows-x86_64/` |

The folder of the source may have spaces or any of `# $ & ' ( ) ;` and the
backquote in its path. The build folder may not, because `make` cannot work in a
folder with spaces, `configure` refuses `# $ & '` and the backquote, and `(`,
`)` and `;` break the compile commands, so for such a source it is
`/tmp/iperf3-build-` and a number made from the path (under `C:\msys64\tmp`).
For such a source, and after `--build-dir DIR`, tell the tests where their helper is:
`test.ps1 -Breaker DIR\src\t_win32_break.exe`, with the folder as Windows names it.
`build.sh` refuses a `--build-dir` that holds files it did not put there, so that
`--clean` never deletes your files.
`build.sh` configures again, and so compiles everything, after an upgrade of
gcc, binutils, the MinGW-w64 runtime or headers, winpthreads or OpenSSL.

Unpack the archive of a newer version into a new folder: unpacked over an old
one, files that the newer version no longer has stay in the build.

If Git changed the line endings when you cloned, the scripts fail with errors
about `\r`. Clone again with `git clone -c core.autocrlf=input`.

### Build with Zig

[Zig](https://ziglang.org/download/) can take the place of gcc: `zig cc` compiles
and links, with the MinGW-w64 runtime and the thread library that Zig brings.
GitHub builds and tests this with Zig 0.17.1, for x86_64 and for ARM64, with and
without OpenSSL. Zig has no OpenSSL, so its static libraries come from MSYS2,
compiled by gcc for x86_64 and by clang for ARM64; all else in the exe is compiled
by Zig.

Unpack Zig's zip for your processor. MSYS2 still gives the shell, the autotools and
the tools that look at the exe, but needs no compiler:

```bash
pacman -S --needed git make autoconf automake libtool \
    mingw-w64-ucrt-x86_64-{llvm-tools,crt,winpthreads,openssl}
export IPERF3_ZIG=C:/zig-x86_64-windows-0.17.1/zig.exe    # the full path
contrib/windows/build.sh --check
```

Then in PowerShell 7:

```powershell
$env:IPERF3_ZIG = 'C:/zig-x86_64-windows-0.17.1/zig.exe'
pwsh -ExecutionPolicy Bypass -File contrib\windows\test.ps1
```

On ARM64, use the **MSYS2 CLANGARM64** shell, the packages
`mingw-w64-clang-aarch64-{llvm-tools,crt,winpthreads,openssl}` and Zig's
`aarch64` zip.

The result is `dist/windows-x86_64-zig/iperf3.exe` (`windows-aarch64-zig` on
ARM64), built in `build-windows-zig/`, so it can be beside one of gcc. Its
`licenses` folder also has Zig's own. The packages `crt` and `winpthreads` are there
for their licence texts only, which Zig's zip lacks. Another version of Zig
or of OpenSSL configures again. The scripts in `contrib/windows/zig` say which options they give
`zig`, and why.

## Test against Linux

`interop.sh` runs TCP, UDP and login tests between the exe and a Linux iperf3, in
both directions. `--linux` is the command that starts the Linux one; its last
word is iperf3. With WSL 2, give the address of each side:

```bash
contrib/windows/interop.sh \
    --linux "wsl.exe -d Ubuntu --exec /tmp/iperf/src/iperf3" \
    --linux-address 172.20.0.2 --windows-address 172.20.0.1 linux-server
```

`ip -4 addr show eth0` and `ip route` (the `default via` address) show them in
Linux. `windows-server` tests the other direction, and leaving both out tests
both; over WSL 2, Windows Firewall may then ask about the Windows server. WSL 1
shares the network, so it needs neither address. But a Linux server in WSL 1
cannot take several UDP streams, not from a Linux client either, so `interop.sh`
skips its three runs with several (`udp-parallel`, `udp-parallel-reverse` and
`udp-bidir`) there. The login runs need OpenSSL on
both sides, and are skipped otherwise; `--require-auth` makes that a failure.

Two runs, `tcp-delay` and `tcp-delay-reverse`, test TCP over a round trip of
100 ms, where a high rate needs several megabytes on their way at once. An
iperf3 built with Cygwin could fail there, with socket buffers that stopped at
1 MB. Each run passes if more than 1.5 MiB were on their way, and prints the
rate. For those runs, Linux holds back for 100 ms every packet that it sends
on the interface of the test (`tc` with `netem`), which other programs in WSL
notice for about 25 seconds. That needs root on the Linux side, as in
`--linux "wsl.exe -d Ubuntu -u root --exec /tmp/iperf/src/iperf3"`, and an
address that is not loopback, so not WSL 1; otherwise the two runs are
skipped. If a run is killed and leaves the delay behind, the next one skips
them with "Exclusivity flag on": `tc qdisc del dev eth0 root`, as root in
Linux, removes it.

## Compare with ntttcp

`compare-ntttcp.ps1` measures the exe and
[ntttcp](https://github.com/microsoft/ntttcp), Microsoft's own test program, in
turns on the loopback address of one computer: one TCP stream, blocks of 128 KB,
three rounds of 10 seconds. It prints the processor's name and a table with
the median of each, iperf3's share of ntttcp's rate, and how many processors
the sender and the receiver kept busy. ntttcp is measured twice, with blocking
calls and with `-a 2`, which keeps two overlapped receives and sends waiting.
`-Iperf3Also '-w 1M', '-l 64K'` adds a row of iperf3 for each set of options.

```powershell
contrib\windows\compare-ntttcp.ps1 -Ntttcp C:\path\to\ntttcp.exe
```

This compares how the two programs use Windows, not a network: nothing leaves
the computer. `test-compare-ntttcp.ps1` tests the script without ntttcp. On
GitHub the jobs `windows-ntttcp-1` to `windows-ntttcp-4` run both, each on a
runner of its own, with further rows of iperf3 for larger socket buffers and
other block sizes, and show the table in their summaries.
Which program is faster has differed from one runner to the next, so read all
four.

## Plain autotools and source archives

Without `build.sh`, the usual commands give the same standalone exe, because on
MinGW static linking is the default:

```bash
autoreconf -fi && ./configure && make && make install
```

`./configure --disable-static-bin` links dynamically instead, and then the exe
needs DLLs from MSYS2. These commands rewrite files that Git tracks, so run them
in a copy of the source, not in a clone that you commit from.

On Windows, `--enable-shared` and `--disable-static` are ignored without
`--disable-static-bin`. With it, no DLL is built either way: `--enable-shared`
still gives a static library, and `--disable-static` makes `make` stop, because
libtool cannot build the DLL.

`make dist`, on Windows or elsewhere, makes a source archive that includes the
Windows files and builds with `build.sh`. Run `autoreconf -fi` first, on Linux
too: the `configure` and `Makefile.in` files in Git do not know the Windows
files, so without it the archive lacks them and no error says so. The same
applies to `--disable-static-bin` on any system: before `autoreconf -fi` it
still links statically.

After you update the source, run `autoreconf -fi && ./configure` again: `make`
alone may not, and the exe can go on refusing an option that it now has.

`make install` does not install the licences; if you pass that exe on, add
those that `build.sh` puts in `licenses`.
`contrib/windows/gate-autotools.sh` checks these two routes.

## Use

Options work as they do elsewhere, except for the ones below. The first time you
run a server, Windows Firewall may ask whether to allow it.

Ctrl+C stops a test and prints the results so far. The other side is told and, as
on Linux, works out its bitrate from the time of its last interval report, so it
can show too much. Before the first report, or with `-i 0`, the time and bitrate
that it shows mean nothing. A second Ctrl+C ends iperf3 without these steps, but
not sooner than 2 seconds after the first, so that a stop under way can print its
results. While iperf3 looks up a host name, Ctrl+C takes effect only when the
lookup ends; a second one ends iperf3 as above. A server in a console window may
be ended without these steps when you sign out or Windows shuts down: its client
is not told, and its `-I` file stays.

iperf3 asks Windows not to slow it down, so a test in a minimized window runs at
full speed.

A Windows client's test limited with `-n` or `-k` ends within 100 ms of
reaching the limit, with `-i 0` too, and reports the time it took. Data still on
the way when the test ends is not counted, so the receiver's total can be a
little under the amount. The reported time is exact only to those 100 ms, so for
a bitrate choose an amount that takes at least a second. Upstream's iperf3, on
other systems, looks at the limit only when a timer wakes it, such as the one
for an interval report. A test with `-F FILE` and none of `-t`, `-n` and `-k` is
limited by the file's size and ends in the same way: on a path slower than the
sender, the last data of the file may then be missing on the server's side.

| Not available | Why |
|---|---|
| `--sctp`, `-X`, `--nstreams`, `-m` (MPTCP), `--no-fq-socket-pacing`, `-L` (flow label) | Windows does not offer them, or not as iperf3 uses them |
| `--fq-rate` on the side that sends | Windows has no fair-queue pacing |
| `-Z` (zero copy) on the side that sends | Windows has no `sendfile` |
| `--skip-rx-copy` on the side that receives | Linux only |

`-Z`, `--fq-rate` and `--skip-rx-copy` work when the other computer does that
part: `-R -Z` with a server that can send with zero copy, `-R --fq-rate` with a
server that can pace, such as one on Linux, or `--skip-rx-copy` without `-R`
with a server that can skip the copy. `-L` is refused with `-R` too, because
iperf3 only sets the label on the client's own connection. A Windows server
refuses a client that asks it for `-Z` or `--skip-rx-copy`. If a client asks a
Windows server to send with `--fq-rate`, the server prints a warning and sends
without it. The server prints a warning for `-L` too, although no iperf3 server
sets that label. With `-J`, the server puts such messages in `warnings` in the
`start` object. After a test whose client asked for `-A n,m`, a Windows server
uses all CPUs again, also if it was started on fewer, as iperf3 does on every
system.

A Windows server ends the setup of a test whose client makes no progress for
`--rcv-timeout` (2 minutes unless you set it), with `-R` too. On a slow link, set
it to more than a few round trips, or the server ends tests that a Linux server
would run: each stream takes a round trip to arrive. Once that client has
sent its test parameters, another client that connects meanwhile is told that the
server is busy. Before that, the server does not answer other callers, for up to
about 20 seconds if the first client stays connected and silent, and they can
fail with a connection error. With a `--rcv-timeout` under 10 seconds, callers
that stay silent can still end another client's setup.

`-S` and `--dscp` are accepted, but Windows may ignore the value, and iperf3
warns about that. Whether it does depends on the version of Windows. Windows 11
(build 26300) marks the packets, on loopback and towards Linux in WSL 2, without
a Quality of Service policy or administrator rights. Windows Server 2025 (build
26100) accepts the value and sends every packet unmarked, on loopback too, and
over IPv6 it does not keep the value at all. Other versions, and marking through
a real network card, have not been checked. iperf3 sets the value with a socket
option; marking on such a Windows would need its Quality of Service interface,
which iperf3 does not use.
iperf3 says "refused" if Windows will not set the value at all, as with cs6 and
cs7 without administrator rights, or a `-S` value with either of its two lowest
bits set. This computer's packets are then unmarked (with `-R` or `--bidir` a
Linux server still marks its own). A Windows server that cannot set its client's
value sends unmarked and says nothing.

`-C` takes `cubic`, `newreno` (or `reno`), `ctcp`, `dctcp`, `ledbat` or `bbr2`
(or `bbr`), where your Windows version has it. With `-V` or `-J`, the results name
the algorithm in use. `-C` is for TCP only: with `-u` it is ignored, as on Linux.
It relies on a socket option that Microsoft does not document, tested on
Windows 11. Over loopback there, without `-w`, `bbr2` reaches only about
60-110 Mbit/s, while `reno`, `dctcp` and `ledbat` reach about 40 Gbit/s. The
results say that `bbr2` is in use, so as far as we know this is Windows and not
iperf3. Do not judge `bbr2` on one computer; its speed over a real network was
not measured. `--snd-timeout` works too, rounded up to whole seconds on an older
Windows. It ends a connection whose data has to be sent again without an answer.
Unlike on Linux, it does not end one whose receiver has stopped reading.

TCP results have `Retr`, `Cwnd`, window sizes and round-trip times, but no
round-trip time variation or reordering count (`-1` in JSON). Windows counts the
bytes sent again, not the segments, so `Retr` is an estimate.

Windows counts CPU time in steps of 15.6 ms, so the CPU figures of short or light
tests are coarse, and can be 0.

- **`-D`** (server in the background): the command returns when the server
  listens, or prints why it could not start. Use `-I FILE` for its process ID and
  `--logfile FILE` for its output, which is otherwise lost. iperf3 refuses an `-I`
  file that is a link or another reparse point. It does not check the folders in
  the path, so keep the file in a folder that only you can write to. Stop the
  server with `taskkill /PID <number>`, without `/F`, from the same sign-in: it
  tells a client that is testing and removes the PID file. First check with
  `tasklist /FI "PID eq <number>"` that the number is still iperf3's: a killed
  server leaves its file, and Windows gives the number to other programs. Such a
  file does not stop a new server, unless another iperf3 now has the number: a
  program with the file name of the new server, or with one that starts with
  `iperf3`.
  PowerShell's `Start-Process -Wait` waits for the background server too and does
  not return: call `iperf3` directly, or use `-PassThru` and `WaitForExit()`. It
  is not a service and ends
  when you sign out; use Task Scheduler or a service wrapper for one that stays.
  A private key with a passphrase does not work with `-D`, because the server
  in the background has no console to ask on.
- **`--gsro`:** Windows offloads sending only. The sending side hands Windows many
  datagrams of the block size in one write, which is faster and sends them in
  bursts. Each write is a burst of up to 64 KB, so a small `-w` loses
  datagrams. It needs Windows 10 version 2004 or later. On an older one, or with
  `-l` too large for the path MTU, the test runs without it and says so. It has
  not been tried on a network card.
- **A stream that cannot send** stops without a message, as on Linux, and the
  test goes on without its data. Only a UDP test with `--gsro` ends with the
  error.
- **UDP receive buffer:** without `-w`, the side that receives asks for 4 MB,
  because Windows' 64 KB is too small for fast tests. Datagrams that are still in
  the buffer when the test ends are not read, so the receiver's total can be a
  little lower than the sender's without any reported as lost.
- **Several UDP streams to a Windows server** (`-P 2` or more, or `--bidir`):
  they share one socket and its receive buffer. One CPU core reads for all of
  them, so the server receives about 6-9 Gbit/s in total on a fast PC with
  datagrams of about 1448 bytes. What arrives faster than it can read is reported
  as lost, so set `-b` to stay below that.
- **Client and server on one computer:** with many streams and `--bidir`, such as
  `-P 64 --bidir`, the threads compete for the CPUs and one direction can get
  little or nothing for some seconds. Use fewer streams, or two computers.
- **`--bind-dev` and `host%device`:** take the interface's name, such as
  `"Ethernet 2"`, or its number (`Get-NetAdapter` shows both). They choose where
  data is sent, not where it is received, so only a client takes them. For a
  server, use `-B <address>`. With `-B`, give an address of the same interface,
  because `-B` can override the choice. For a link-local address
  (`fe80::...%N`) only the number works.
- **`-M`:** needs a recent Windows 10 or later. The smallest value is 536 over IPv4
  and 1220 over IPv6; the client refuses less. So does a Windows server that would
  send (`-R` or `--bidir`) over IPv6, because Windows would not limit its segments.
- **`--cport`:** after a TCP test, wait a few minutes before you use the same port
  again. Until then Windows can hold the old connection, and the test fails with
  "timed out".
- **`-A`:** takes CPUs 0 to 63 only.
- **Text and file names in other languages:** need Windows 10 version 1903 or later.
  While iperf3 writes to a console, it sets the console's code page to UTF-8, and
  puts the old one back when it ends. A process that is killed (`taskkill /F`)
  cannot do that; `chcp` then sets it. If two iperf3 share a console, the first one
  that set UTF-8 restores the old page when it ends, so later non-ASCII text from
  the other can look wrong.
- **What has been tested:** Windows 11 (build 26300), with everything on one
  computer: over loopback, and Windows clients against a Linux iperf3 server in
  WSL 2. Nothing was
  measured between two computers, so `Retr` above 0, `-C` and `--gsro` on a real
  network, and DSCP marking there are untried. So is Windows 10. The builds on
  GitHub run the loopback tests on Windows Server, and the tests against a Linux
  iperf3 there: in WSL 1 in both directions with logins, except several UDP
  streams to a Linux server, which a second job runs in WSL 2. A Windows server
  with Linux clients in WSL 2 has not been tested. No test covers two UDP
  senders with the same link-local address on different interfaces, a real
  report that a datagram's time to live expired on the way, which loopback
  cannot produce, or the raised priority of the main thread.

## For maintainers

- Windows code is in `src/win32/`. Changes to shared files are small, and
  guarded by `_WIN32` or without effect on other platforms: binary file mode, a
  `SIGPIPE` guard, error numbers passed through macros that change nothing there,
  an initialised buffer, a check before a `close`, a few locals and braces, and
  the build files (which also add the Windows files and the test keys to
  `make dist`). Two changes do reach other platforms: `stream_sum_rtt` is 64-bit,
  and `--disable-static-bin` now turns static linking off.
- `src/win32/include/` has stand-ins for POSIX headers. All of them include
  `win32_compat.h`, which redirects socket calls to wrappers.
- Windows keeps files and sockets apart. `read`, `write` and `close` mean sockets
  everywhere except in `iperf_api.c`, where they mean files.

To take changes from upstream:

1. Merge `esnet/iperf`'s `master` into this branch.
2. Check any new `read`, `write` or `close` call: in `iperf_api.c` it must be for
   a file, and in any other file for a socket.
3. Run `contrib/windows/build.sh --clean --check` and `contrib\windows\test.ps1`.
4. Do not commit the `configure`, `Makefile.in` or other files that autoconf
   generates. `build.sh` works on a copy in `build-windows/`, so it does not
   change yours.
