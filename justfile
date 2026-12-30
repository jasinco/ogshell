# https://just.systems: `just` lists the recipes, `just reload` runs one

[private]
default:
    @just --list --unsorted

# Build all programs, or just these, if something in them has changed
build *apps:
    make {{ apps }}

# Run all tests
test:
    odin test cmd/ogbar
    odin test launcher
    odin test shell/sysinfo
    odin test shell/weather

# Build ogbar and restart it (saving config.dln doesn't need this)
reload: (build "ogbar")
    #!/bin/sh
    # Only this session's bar, and only once the build has worked. Notifications in its list are lost.
    bar='{{ justfile_directory() }}/ogbar'
    answers() { "$bar" msg outputs >/dev/null 2>&1; }
    wait_until() { i=0; until "$@"; do i=$((i + 1)); [ $i -lt 50 ] || return 1; sleep 0.1; done; }
    gone() { ! answers; }

    if answers; then
        "$bar" msg quit >/dev/null
        wait_until gone || { echo "ogbar doesn't quit" >&2; exit 1; }
        sleep 0.3
    fi
    # started by the compositor, so that it doesn't end with this terminal
    if [ -n "${NIRI_SOCKET:-}" ]; then
        niri msg action spawn -- "$bar"
    else
        setsid -f "$bar" >/dev/null 2>&1 </dev/null
    fi
    wait_until answers || { echo "ogbar didn't start; run $bar to see why" >&2; exit 1; }
    echo "ogbar is running; config: $("$bar" msg reload)"

# Build oglock and install it for all users; asks for sudo, then for your password to test it
install-oglock: (build "oglock")
    #!/bin/sh
    # Owned by root, so that no other program of yours can replace your lock screen.
    set -e
    to=/usr/local/bin/oglock
    sudo install -m755 -o root -g root '{{ justfile_directory() }}/oglock' $to
    echo "Installed. Now the test, which doesn't lock anything:"
    $to --check
    first=$(command -v oglock || true)
    [ "$first" = $to ] || echo "Note: \"oglock\" still runs ${first:-nothing}, not $to" >&2
