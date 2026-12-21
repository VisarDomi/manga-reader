#!/bin/sh
# Installs or updates the Hetzner Home search service (manga-search.service, 127.0.0.1:7713).
#   server/deploy-hetzner.sh                    install code + unit and restart
#   server/deploy-hetzner.sh --install-secrets  also write /etc/manga-search.env from this PC's keys
# Never prints a key. The edge route is installed separately by
# environment services/hetzner-pc/pc_apps.py install edge.
set -eu
host=${MANGA_SEARCH_HOST:-erdal@157.90.28.14}
here=$(cd "$(dirname "$0")" && pwd)
secrets=no
if [ "${1:-}" = "--install-secrets" ]; then secrets=yes; fi
if [ "$#" -gt 1 ]; then echo "usage: $0 [--install-secrets]" >&2; exit 2; fi

if [ "$secrets" = yes ]; then
    # Read the keys on the PC without echoing them; the OpenCode Go key comes from the same
    # credential store eb-ai/T3 Code use (or OPENCODE_API_KEY if set in the environment).
    python3 - <<'PY' | ssh -o BatchMode=yes "$host" "sudo -n sh -c 'umask 077; cat > /etc/manga-search.env'"
import json, os, sqlite3, sys
from pathlib import Path
key = os.environ.get("OPENCODE_API_KEY")
if not key:
    db = sqlite3.connect("file:" + str(Path.home() / ".local/share/opencode/opencode.db") + "?mode=ro", uri=True)
    try:
        row = db.execute("select value from credential where integration_id='opencode-go' and active=1 order by time_updated desc limit 1").fetchone()
    finally:
        db.close()
    if not row:
        raise SystemExit("OpenCode Go credential not found on this PC")
    key = json.loads(row[0])["key"]
reader = (Path.home() / ".local/share/manga-reader/backups/access-key").read_text().strip()
if not key or not reader:
    raise SystemExit("Missing OpenCode Go or manga reader access key")
sys.stdout.write("OPENCODE_API_KEY=" + key + "\nMANGA_SEARCH_ACCESS_KEY=" + reader + "\n")
PY
    echo "wrote /etc/manga-search.env on $host"
fi

stage=/tmp/manga-search-stage.$$
ssh -o BatchMode=yes "$host" "rm -rf $stage && mkdir -p $stage"
scp -q -o BatchMode=yes "$here/search.mjs" "$here/search-server.mjs" "$here/durable.mjs" "$here/manga-search.service" "$host:$stage/"
ssh -o BatchMode=yes "$host" "sudo -n sh -s $stage" <<'REMOTE'
set -eu
stage=$1
id mangasearch >/dev/null 2>&1 || useradd --system --home-dir /var/lib/manga-search --no-create-home --shell /usr/sbin/nologin mangasearch
install -d -m 755 -o root -g root /opt/manga-search
install -m 644 -o root -g root "$stage/search.mjs" "$stage/search-server.mjs" "$stage/durable.mjs" /opt/manga-search/
install -m 644 -o root -g root "$stage/manga-search.service" /etc/systemd/system/manga-search.service
if [ ! -s /etc/manga-search.env ]; then
    echo "missing /etc/manga-search.env; run deploy-hetzner.sh --install-secrets first" >&2
    rm -rf "$stage"
    exit 1
fi
chown root:root /etc/manga-search.env
chmod 600 /etc/manga-search.env
systemctl daemon-reload
systemctl enable manga-search.service >/dev/null 2>&1
systemctl restart manga-search.service
rm -rf "$stage"
sleep 1
systemctl is-active --quiet manga-search.service
echo "manga-search.service active on 127.0.0.1:7713"
REMOTE
