#!/usr/bin/env bash
# Contract test for env-idempotence-snapshot.py (ENV2-4): snapshot determinism,
# named divergences per mutation (DB row, has_file flip, download change,
# dados/animes addition) and the /opt/stacks production refusal. Temp dirs only.
set -u
cd "$(dirname "$0")/../.." || exit 1

PY=scripts/tests/env-idempotence-snapshot.py
TMP="$(mktemp -d "${TMPDIR:-/tmp}/envidem-test.XXXXXX")" || exit 1
trap 'rm -rf "$TMP"' EXIT
checks=0
fails=0

ok() { checks=$((checks + 1)); echo "ok - $1"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); echo "FAIL - $1 :: ${2:-}"; }

build_fixture() {
    local root="$1"
    mkdir -p "$root/stack/anime-data" "$root/stack/hub-data" \
        "$root/stack/dados/animes/Show" "$root/media/downloads" "$root/media/animes/Show"
    printf 'fixture-episode-bytes' > "$root/media/downloads/ep1.mkv"
    printf 'sentinel-dados' > "$root/stack/dados/animes/Show/ep1.mkv"
    printf 'sentinel-media' > "$root/media/animes/Show/ep1.mkv"
    python3 - "$root" <<'PY'
import sqlite3, sys
from pathlib import Path
root = Path(sys.argv[1])
tracker = sqlite3.connect(root / "stack/anime-data/anideck.db")
tracker.executescript("""
CREATE TABLE series (id INTEGER PRIMARY KEY, title_romaji TEXT);
CREATE TABLE episodes (id INTEGER PRIMARY KEY, series_id INT, season INT, number INT, has_file INT);
CREATE TABLE episode_files (id INTEGER PRIMARY KEY, episode_id INT, path TEXT);
CREATE TABLE queue_items (id TEXT PRIMARY KEY, state TEXT);
CREATE TABLE releases (id INTEGER PRIMARY KEY, title TEXT);
INSERT INTO series VALUES (1, 'Fixture Show');
INSERT INTO episodes VALUES (1, 1, 1, 1, 1), (2, 1, 1, 2, 0);
INSERT INTO episode_files VALUES (1, 1, '/animes/Fixture Show/ep1.mkv');
INSERT INTO queue_items VALUES ('q1', 'imported');
INSERT INTO releases VALUES (1, 'Fixture Show - 01.mkv');
""")
tracker.commit(); tracker.close()
hub = sqlite3.connect(root / "stack/hub-data/event-hub.db")
hub.executescript("CREATE TABLE events (id INTEGER PRIMARY KEY, topic TEXT); INSERT INTO events VALUES (1, 'download.completed');")
hub.commit(); hub.close()
PY
}

snap() { python3 "$PY" snapshot "$1/stack" "$1/media" "$2" >/dev/null; }
cmp() { python3 "$PY" compare "$1" "$2"; }

build_fixture "$TMP/base"
snap "$TMP/base" "$TMP/before.json" && ok "snapshot before gerado" || bad "snapshot before gerado"
snap "$TMP/base" "$TMP/before2.json" && ok "snapshot before2 gerado" || bad "snapshot before2 gerado"
if cmp "$TMP/before.json" "$TMP/before2.json" >/dev/null; then
    ok "determinismo: snapshots sem mudanca comparam iguais (positivo)"
else
    bad "determinismo: snapshots sem mudanca comparam iguais (positivo)"
fi

# Mutation 1: DB logical change (row title) -> named table divergence.
cp -a "$TMP/base" "$TMP/mut-db"
python3 -c "import sqlite3; c=sqlite3.connect('$TMP/mut-db/stack/anime-data/anideck.db'); c.execute(\"UPDATE series SET title_romaji='Changed' WHERE id=1\"); c.commit(); c.close()"
snap "$TMP/mut-db" "$TMP/mut-db.json"
out="$(cmp "$TMP/before.json" "$TMP/mut-db.json" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q "DIVERGE db anime-data/anideck.db tabela series" <<<"$out"; then
    ok "mutacao DB nomeada (negativo)"
else
    bad "mutacao DB nomeada (negativo)" "rc=$rc out=$out"
fi

# Mutation 2: has_file flip 1 -> 0 -> has_file projection named.
cp -a "$TMP/base" "$TMP/mut-hasfile"
python3 -c "import sqlite3; c=sqlite3.connect('$TMP/mut-hasfile/stack/anime-data/anideck.db'); c.execute('UPDATE episodes SET has_file=0 WHERE id=1'); c.commit(); c.close()"
snap "$TMP/mut-hasfile" "$TMP/mut-hasfile.json"
out="$(cmp "$TMP/before.json" "$TMP/mut-hasfile.json" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q "episodes has_file: with_file 1 -> 0" <<<"$out"; then
    ok "mutacao has_file nomeada (negativo)"
else
    bad "mutacao has_file nomeada (negativo)" "rc=$rc out=$out"
fi

# Mutation 3: download content changed + file removed from downloads.
cp -a "$TMP/base" "$TMP/mut-download"
printf 'tampered' > "$TMP/mut-download/media/downloads/ep1.mkv"
printf 'extra' > "$TMP/mut-download/media/downloads/extra.mkv"
snap "$TMP/mut-download" "$TMP/mut-download.json"
out="$(cmp "$TMP/before.json" "$TMP/mut-download.json" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q "arvore downloads: arquivo alterado ep1.mkv" <<<"$out" \
   && grep -q "arvore downloads: arquivo novo extra.mkv" <<<"$out"; then
    ok "mutacoes em downloads nomeadas (negativo)"
else
    bad "mutacoes em downloads nomeadas (negativo)" "rc=$rc out=$out"
fi

# Mutation 4: new file under destination dados/animes -> named.
cp -a "$TMP/base" "$TMP/mut-dados"
printf 'intrusivo' > "$TMP/mut-dados/stack/dados/animes/Show/intruso.txt"
snap "$TMP/mut-dados" "$TMP/mut-dados.json"
out="$(cmp "$TMP/before.json" "$TMP/mut-dados.json" 2>&1)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q "arvore dados-animes: arquivo novo Show/intruso.txt" <<<"$out"; then
    ok "arquivo novo em dados/animes nomeado (negativo)"
else
    bad "arquivo novo em dados/animes nomeado (negativo)" "rc=$rc out=$out"
fi

# Positive control: the untouched base still compares equal to itself after
# all mutations elsewhere (clones live at different paths, and a stack_dir
# mismatch is itself a named divergence by design).
if cmp "$TMP/before.json" "$TMP/before.json" >/dev/null; then
    ok "controle positivo: mesmo estado compara igual"
else
    bad "controle positivo: mesmo estado compara igual"
fi

# Production refusal: direct path and symlink into /opt/stacks, exit 2 named.
out="$(python3 "$PY" snapshot /opt/stacks/anime2 "$TMP/base/media" "$TMP/prod.json" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && grep -q "RECUSADO stack_dir sob producao" <<<"$out" && [ ! -e "$TMP/prod.json" ]; then
    ok "recusa /opt/stacks/anime2 direta, sem escrever snapshot (negativo)"
else
    bad "recusa /opt/stacks/anime2 direta, sem escrever snapshot (negativo)" "rc=$rc out=$out"
fi
ln -s /opt/stacks/anime2 "$TMP/linkstack"
out="$(python3 "$PY" snapshot "$TMP/linkstack" "$TMP/base/media" "$TMP/prod2.json" 2>&1)"; rc=$?
if [ "$rc" -eq 2 ] && grep -q "RECUSADO stack_dir sob producao" <<<"$out" && [ ! -e "$TMP/prod2.json" ]; then
    ok "recusa symlink para /opt/stacks/anime2, sem escrever snapshot (negativo)"
else
    bad "recusa symlink para /opt/stacks/anime2, sem escrever snapshot (negativo)" "rc=$rc out=$out"
fi

echo "CHECKS=$checks FAILS=$fails"
[ "$fails" -eq 0 ]
