#!/bin/bash

systemctl="$(command -v systemctl)"

CMD="$1"
shift
args=""
if [ $# -gt 0 ]; then
    args="$(printf "%q " "$@")"
fi

case "$CMD" in
    maas|/snap/bin/maas)
        CMD="snap run maas"
        stdin_mode=null
        ;;
esac

. /etc/lsb-release


if [ ! -e /var/lib/apt/lists ]; then
    apt-get update
fi

# When MAAS is already initialized, don't call systemctl exit after the snap
# install so systemd stays alive with the MAAS pebble services running.
MAAS_INITIALIZED=""
if [ -f /var/snap/maas/current/regiond.conf ]; then
    MAAS_INITIALIZED=true
fi

if [ -n "$MAAS_INITIALIZED" ]; then
cat > /usr/local/bin/docker_commandline.sh <<'EOF'
#!/bin/bash
export PATH="/snap/bin:/usr/bin:/bin:/usr/sbin:/sbin"
echo "MAAS already initialized, snap services will start via snapd"
# rackd must use localhost so it can reach regiond from inside the container
# (hairpin NAT doesn't work: container can't reach its own published host ports)
for rackd_conf in /var/snap/maas/*/rackd.conf; do
    [ -f "$rackd_conf" ] && sed -i 's|maas_url: http://[^:]*:5240/MAAS|maas_url: http://127.0.0.1:5240/MAAS|g' "$rackd_conf"
done
exit 0
EOF
else
cat > /usr/local/bin/docker_commandline.sh <<EOF
#!/bin/bash
# Default environment variables

# Recreate the initial environment from docker run
$(export -p)

# Force these environment variables
export PATH="/snap/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export SNAPCRAFT_BUILD_ENVIRONMENT=host
export SNAPCRAFT_MANAGED_MODE=y

# Run the command
echo "Executing: '$CMD $args'"
$CMD $args
/bin/systemctl exit \$?
EOF
fi
chmod +x /usr/local/bin/docker_commandline.sh

cat > /etc/systemd/system/docker-exec.service <<EOF
[Unit]
Description=Docker commandline
Wants=snapd.seeded.service
After=snapd.service snapd.socket snapd.seeded.service

[Service]
ExecStartPre=/bin/bash -c '/usr/bin/snap install /snapd.snap --dangerous < /dev/null'
ExecStartPre=/bin/bash -c '/usr/bin/snap install maas ${MAAS_CHANNEL:+--channel=$MAAS_CHANNEL} ${MAAS_REVISION:+--revision=$MAAS_REVISION} < /dev/null'
ExecStart=/usr/local/bin/docker_commandline.sh
Environment="SNAPPY_LAUNCHER_INSIDE_TESTS=true"
Environment="LANG=en_US.UTF-8"
Restart=no
Type=oneshot
StandardInput=null
StandardOutput=journal
StandardError=journal
WorkingDirectory=$PWD

[Install]
WantedBy=default.target
EOF

"$systemctl" enable docker-exec.service


# The presence of either .dockerenv or /run/.containerenv cause maas to
# incorrectly stage more than it should (e.g. libc and systemd). Remove them.
if [ -f /.dockerenv ]; then
    rm -f /.dockerenv
fi
if [ -f /run/.containerenv ]; then
    umount /run/.containerenv
    rm -f /run/.containerenv
fi

if grep -q securityfs /proc/filesystems; then
    mount -o rw,nosuid,nodev,noexec,relatime securityfs -t securityfs /sys/kernel/security
fi
mount -t tmpfs tmpfs /run
mkdir -p /run/lock
mount -t tmpfs tmpfs /run/lock
# Firewall for interfaces whose clients must not reach MAAS. The rules file is supplied at run time and
# refers to them as $guarded, found here from their addresses (MAAS_GUARD_ADDRS). Refuse to start rather
# than run MAAS unguarded.
if [ -f /etc/maas-guard.nft ]; then
    guarded=""
    for addr in $MAAS_GUARD_ADDRS; do
        ifname=$(ip -o -4 addr show | awk -v a="$addr/" 'index($4, a) == 1 { print $2 }')
        [ -n "$ifname" ] || { echo "maas-guard: no interface has $addr" >&2; exit 1; }
        guarded="$guarded${guarded:+, }\"$ifname\""
    done
    [ -n "$guarded" ] || { echo "maas-guard: MAAS_GUARD_ADDRS is empty" >&2; exit 1; }
    { echo "define guarded = { $guarded }"; cat /etc/maas-guard.nft; } | nft -f - || exit 1
    echo "maas-guard: loaded for $guarded"
fi

# An initialised region keeps its database address in regiond.conf; let the environment set it.
if [ -n "${MAAS_DB_HOST:-}" ]; then
    for conf in /var/snap/maas/*/regiond.conf; do
        [ -f "$conf" ] || continue
        sed -i "s|^database_host:.*|database_host: $MAAS_DB_HOST|; s|^database_port:.*|database_port: ${MAAS_DB_PORT:-5432}|" "$conf"
    done
fi

exec /lib/systemd/systemd --system --system-unit docker-exec.service
