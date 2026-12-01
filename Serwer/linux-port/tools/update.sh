#!/bin/sh
# =============================================================================
#  update.sh -- the 2.x (mt2009) line's update on Linux, without the launcher.
#
#  The 1.x line updates a Linux server by refreshing a git checkout of the
#  repository and re-running its installer (installer/install.sh, m2-updater).
#  That path knows nothing about this line: the repository's root VERSION is
#  the 1.x line's, install.sh stages the 1.x tree over whatever it finds, and
#  a 2.x server that ran it ended up with VERSION 1.33.3, the 1.x rates
#  script and a panel that could not talk to its game (l0st3k, 12 September:
#  "checkout z main melduje 1.33.3", rates stuck in state=running for 12 h,
#  no stalls, the panel's update stopping at 40%).
#
#  This line is delivered the way the Windows launcher delivers it: a package
#  zip published on GitHub and named by update-manifest-mt2009.json. This
#  script does exactly that on Linux --
#
#      sh linux-port/tools/update.sh            # from the server folder
#
#  1. reads the manifest (GitHub contents API, then raw as a fallback),
#  2. downloads the server zip it names, checks its SHA-256,
#  3. unpacks it over this folder (files the zip carries are replaced; .env,
#     docker-compose.override.yml and everything else stay as they are),
#  4. runs `docker compose up -d --build' in linux-port/docker,
#  5. removes the images and the build cache the rebuild left behind.
#
#  Nothing here removes a volume: the database, characters, items and guilds
#  are in volumes, and `down' does not appear in this file in any form. What
#  step 5 prunes is images and build cache only (M2_UPDATE_PRUNE=0 keeps them).
#
#  `sh update.sh watch' is the updater container's mode: it polls the panel's
#  spool for a request (the same request/update.status/update.log files the
#  1.x m2-updater uses, see linux-port/docker/updater/bin/m2-updater) and runs
#  the sequence above on each one. `sh update.sh check' only prints what is
#  installed and what is published.
#
#  A tool that has read the manifest and fetched and checked the package
#  itself (Tyrion's m2-vps-update) hands both over instead of letting this
#  script fetch them a second time, when the manifest may have moved on:
#
#      M2_UPDATE_MANIFEST_FILE=/path/manifest.json \
#      M2_UPDATE_ZIP=/path/metin2-server-update-X.Y.Z.zip \
#          sh linux-port/tools/update.sh run
#
#  The update then runs on exactly the bytes that tool checked. The SHA-256 is
#  still checked against the manifest, and the zip's own VERSION has to be the
#  manifest's. `run' only: `watch' always reads what is published.
#
#  The protected server (29 September): a folder with linux-port/PROTECTED
#  builds its game image from ready-made binaries and takes the manifest's
#  "serverProtected" package, never the ordinary "server" one. Once the
#  manifest says the line is protected ("protectedFrom"), an ordinary folder
#  takes "serverProtected" too: its game data (share/) is copied from the
#  src/serverfiles/share it already has, the package is unpacked, and the
#  marker is written last - the world stays, and the old sources stay on the
#  disk, which the protected build context leaves out. What a package is, is
#  read from its own files before anything is unpacked. A folder an update.sh
#  older than this one moved to the protected package and left unbuilt is
#  finished on the next run.
#
#  Needs: docker with compose, and either python3 or curl + unzip + sha256sum.
# =============================================================================
set -u

# Fedora installations use rootless Podman. Keep Docker Compose as the fallback
# for Debian/Ubuntu and VPS installs; updates only rebuild the game stack, not
# the optional web panels whose source build context may not be in this pack.
if command -v podman-compose >/dev/null 2>&1 && command -v podman >/dev/null 2>&1; then
    M2_CONTAINER_RUNTIME=podman
    M2_COMPOSE_RUNTIME=podman-compose
elif command -v docker >/dev/null 2>&1; then
    M2_CONTAINER_RUNTIME=docker
    M2_COMPOSE_RUNTIME=docker-compose
else
    echo "update.sh: install podman-compose or Docker Compose first" >&2
    exit 1
fi
compose() {
    if [ "$M2_COMPOSE_RUNTIME" = podman-compose ]; then
        podman-compose "$@"
    else
        docker compose "$@"
    fi
}
container() { "$M2_CONTAINER_RUNTIME" "$@"; }

# The server folder is two levels up from this file (Serwer/linux-port/tools).
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=${M2_UPDATE_STACK_DIR:-$(cd "$HERE/../.." && pwd)}
COMPOSE_DIR="$ROOT/linux-port/docker"
REPO=${M2_UPDATE_REPO:-TieruYT/metin2-playerbots}
BRANCH=${M2_UPDATE_BRANCH:-main}
MANIFEST_NAME=update-manifest-mt2009.json
SPOOL=${M2_UPDATE_SPOOL:-/opt/m2update}
POLL=${M2_UPDATE_POLL:-5}
# The package is fetched and checked on the server folder's own disk, never
# in /tmp: Debian 13 mounts /tmp as a tmpfs, which is memory, and a VPS whose
# world had grown into its last hundred megabytes of RAM (no swap) took the
# 139 MB zip into that memory, stalled in the download for twenty minutes and
# answered no SSH for all of them (IRON, 10 October). On the disk it is page
# cache the kernel can give back. M2_UPDATE_WORK_DIR puts it elsewhere.
WORK_BASE=${M2_UPDATE_WORK_DIR:-$ROOT}
WORK=$WORK_BASE/.m2-update.$$
# `check' reads only the manifest, into /tmp: it may run where the server
# folder is not writable.
CHECK_TMP=${TMPDIR:-/tmp}/m2-update-check.$$

now() { date '+%Y-%m-%d %H:%M:%S'; }
say() { printf '%s [update] %s\n' "$(now)" "$*"; }
die() { say "ERROR: $*"; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# ---- the pieces that need a tool ---------------------------------------------
# GitHub's raw CDN can lag a release by minutes; the contents API does not.
fetch_text() {
    _url=$1
    if have python3; then
        python3 - "$_url" <<'EOF'
import sys, urllib.request
req = urllib.request.Request(sys.argv[1], headers={
    'User-Agent': 'metin2-playerbots-update/2 (+https://github.com/TieruYT/metin2-playerbots)',
    'Accept': 'application/vnd.github.raw+json'})
sys.stdout.write(urllib.request.urlopen(req, timeout=30).read().decode('utf-8', 'replace'))
EOF
    elif have curl; then
        # Bounded, like python's timeout above: a connection that stalls
        # without failing held "[1/4] reading what is published" for good,
        # and the raw CDN fallback below only runs once this one gives up.
        curl -fsSL --connect-timeout 20 --max-time 60 -A 'metin2-playerbots-update/2' -H 'Accept: application/vnd.github.raw+json' "$_url"
    else
        die "neither python3 nor curl is installed"
    fi
}

fetch_manifest() {
    fetch_text "https://api.github.com/repos/$REPO/contents/$MANIFEST_NAME?ref=$BRANCH" 2>/dev/null \
        || fetch_text "https://raw.githubusercontent.com/$REPO/$BRANCH/$MANIFEST_NAME"
}

# manifest_field FILE KEY [BLOCK] -> a package block's field (version, url,
# sha256); the block is "server" unless named ("serverProtected").
manifest_field() {
    _mblock=${3:-server}
    if have python3; then
        python3 - "$1" "$2" "$_mblock" <<'EOF'
import json, sys
m = json.load(open(sys.argv[1], encoding='utf-8-sig'))
b = m.get(sys.argv[3]) or {}
print(b.get(sys.argv[2], '') if isinstance(b, dict) else '')
EOF
    else
        # No JSON parser without python: take the block by hand. The manifest
        # is written by us, two spaces of indentation, one key a line; the
        # quote after the name keeps "server" from matching "serverProtected".
        sed -n "/\"$_mblock\"/,/}/p" "$1" | sed -n "s/.*\"$2\": *\"\([^\"]*\)\".*/\1/p" | head -n 1
    fi
}

# manifest_top FILE KEY -> a top-level string of the manifest (protectedFrom).
manifest_top() {
    if have python3; then
        python3 - "$1" "$2" <<'EOF'
import json, sys
m = json.load(open(sys.argv[1], encoding='utf-8-sig'))
v = m.get(sys.argv[2], '')
print(v if isinstance(v, str) else '')
EOF
    else
        sed -n "s/^  \"$2\": *\"\([^\"]*\)\".*/\1/p" "$1" | head -n 1
    fi
}

download() {
    _url=$1; _out=$2
    if have curl; then
        # A transfer that stalls is given up after two minutes under 10 kB/s
        # and started again: one that never failed held "[2/4] downloading"
        # for twenty minutes, until GitHub closed the stream (IRON, 10
        # October). --retry does not take every error (curl's 92, a broken
        # HTTP/2 stream, is not one), so the attempts are ours.
        _try=1
        while :; do
            rm -f "$_out"
            curl -fL --retry 3 --connect-timeout 20 --speed-limit 10240 --speed-time 120 \
                -A 'metin2-playerbots-update/2' -o "$_out" "$_url" && return 0
            [ "$_try" -ge "${M2_UPDATE_DOWNLOAD_TRIES:-3}" ] && return 1
            _try=$((_try + 1))
            note "   the download broke off - trying again ($_try of ${M2_UPDATE_DOWNLOAD_TRIES:-3})"
            sleep "${M2_UPDATE_RETRY_SLEEP:-5}"
        done
    elif have python3; then
        python3 - "$_url" "$_out" <<'EOF'
import sys, urllib.request, shutil
req = urllib.request.Request(sys.argv[1], headers={'User-Agent': 'metin2-playerbots-update/2'})
with urllib.request.urlopen(req, timeout=120) as r, open(sys.argv[2], 'wb') as f:
    shutil.copyfileobj(r, f)
EOF
    else
        die "neither curl nor python3 is installed"
    fi
}

sha256_of() {
    if have sha256sum; then sha256sum "$1" | cut -d' ' -f1
    elif have shasum; then shasum -a 256 "$1" | cut -d' ' -f1
    elif have python3; then python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
    else die "no sha256sum, shasum or python3 to check the download with"
    fi
}

# The VERSION at the root of a package zip, or nothing when it cannot be read
# (no tool, or a zip without one): a manifest naming one version and a zip
# carrying another is refused before anything is unpacked.
zip_version() {
    if have python3; then
        python3 - "$1" 2>/dev/null <<'EOF'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
for info in z.infolist():
    if info.filename.replace('\\', '/') == 'VERSION':
        print(z.read(info).decode('ascii', 'replace').strip())
        break
EOF
    elif have unzip; then
        unzip -p "$1" VERSION 2>/dev/null | tr -d '\r\n '
    fi
}

# The names in a package zip, one a line, with forward slashes (a zip Windows
# made may carry backslashes).
zip_names() {
    if have python3; then
        python3 - "$1" 2>/dev/null <<'EOF'
import sys, zipfile
for info in zipfile.ZipFile(sys.argv[1]).infolist():
    print(info.filename.replace('\\', '/'))
EOF
    elif have unzip; then
        # Info-ZIP lists names alone; busybox's unzip only as a table, whose
        # rows between the two dashed lines are length, date, time, name. (A
        # pipe's status is its last command's, so -Z1 is asked on its own.)
        if _znames=$(unzip -Z1 "$1" 2>/dev/null); then
            printf '%s\n' "$_znames" | tr '\\' '/'
        else
            unzip -l "$1" 2>/dev/null | awk '/^ *-----/ { n++; next } n == 1 { sub(/^ *[0-9]+ +[^ ]+ +[^ ]+ +/, ""); print }' | tr '\\' '/'
        fi
    fi
}

# One file of a package zip to stdout, by its name with forward slashes.
zip_cat() {
    if have python3; then
        python3 - "$1" "$2" 2>/dev/null <<'EOF'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
for info in z.infolist():
    if info.filename.replace('\\', '/') == sys.argv[2]:
        sys.stdout.buffer.write(z.read(info))
        break
EOF
    elif have unzip; then
        unzip -p "$1" "$2" 2>/dev/null
    fi
}

# The zip is laid out relative to the server folder (VERSION, CHANGELOG.md,
# linux-port/..., launcher/..., tools/...), with backslashes in some entry
# names -- Windows made it. Python's zipfile takes both; unzip needs the
# names normalised, so python is preferred.
#
# Every file is written beside its place and renamed onto it, never written
# into it. The package carries this script, and sh reads a script as it runs
# it: overwritten in place, the running copy went on reading the new one from
# its old offset, a line cut in half, and ended "Unterminated quoted string"
# (code 2) after an update that had worked (Tyrion, 23 September, on a mock
# server). A rename leaves the running shell its own file. A file that was
# there keeps its mode; a new .sh is made executable.
#
# Every file of the zip is written out first and only then are they renamed
# into place: a zip that cannot be read to its end, or a disk that fills
# halfway, leaves the folder as it was and not half the one version and half
# the other. A third argument names a file that is left out - the protected
# package's marker, which run_update writes last.
unpack_over() {
    _zip=$1; _dst=$2; _skip=${3:-}
    if have python3; then
        python3 - "$_zip" "$_dst" "$_skip" <<'EOF'
import os, shutil, sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); dst = sys.argv[2]; skip = sys.argv[3]
pid = os.getpid(); staged = []; made = []
def makedirs(path):
    # Every level made here, for a failure to take away again.
    missing, p = [], path
    while p and not os.path.isdir(p) and os.path.dirname(p) != p:
        missing.append(p)
        p = os.path.dirname(p)
    os.makedirs(path, exist_ok=True)
    made.extend(reversed(missing))
try:
    for info in z.infolist():
        name = info.filename.replace('\\', '/')
        if name.startswith('/') or '..' in name.split('/'):
            continue
        if name.endswith('/'):
            # An empty folder the package carries (a directory entry).
            makedirs(os.path.join(dst, *name.rstrip('/').split('/')))
            continue
        if name == skip:
            continue
        target = os.path.join(dst, *name.split('/'))
        makedirs(os.path.dirname(target))
        temp = '%s.m2-update.%d' % (target, pid)
        staged.append((temp, target))
        with z.open(info) as src, open(temp, 'wb') as out:
            shutil.copyfileobj(src, out)
        try:
            if os.path.exists(target):
                os.chmod(temp, os.stat(target).st_mode & 0o7777)
            if name.endswith('.sh'):
                os.chmod(temp, 0o755)
        except OSError:
            pass
except BaseException:
    for temp, _ in staged:
        try:
            os.remove(temp)
        except OSError:
            pass
    for d in reversed(made):
        try:
            os.rmdir(d)
        except OSError:
            pass
    raise
n = 0
for temp, target in staged:
    try:
        os.replace(temp, target)
    except OSError:
        # A file system that will not rename onto an open file (a Windows
        # folder shared into a container) gets it written in place, as
        # before; the dispatch at the bottom still keeps this script safe.
        with open(temp, 'rb') as src, open(target, 'wb') as out:
            shutil.copyfileobj(src, out)
        os.remove(temp)
    n += 1
print('unpacked %d files' % n)
EOF
    elif have unzip; then
        _stage="$_dst/.m2-update-unpack.$$"
        rm -rf "$_stage"
        mkdir -p "$_stage" && unzip -o -q "$_zip" -d "$_stage" || { rm -rf "$_stage"; return 1; }
        [ -n "$_skip" ] && rm -f "$_stage/$_skip"
        ( cd "$_stage" && find . -type d -empty ) | while IFS= read -r _d; do
            mkdir -p "$_dst/${_d#./}"
        done
        ( cd "$_stage" && find . -type f ) | while IFS= read -r _f; do
            _f=${_f#./}
            [ -x "$_dst/$_f" ] && chmod +x "$_stage/$_f"
            mkdir -p "$(dirname "$_dst/$_f")" && mv -f "$_stage/$_f" "$_dst/$_f" || exit 1
        done
        _rc=$?
        rm -rf "$_stage"
        return $_rc
    else
        die "neither python3 nor unzip is installed"
    fi
}

# ---- the protected server ------------------------------------------------------
# The Windows launcher's Test-M2ProtectedServer: linux-port/PROTECTED, which a
# full protected package brings and a protected update writes last. Never
# guessed from the shape of the tree.
is_protected() { [ -f "$ROOT/linux-port/PROTECTED" ]; }

# What the package is by its own files: "protected" when it carries the marker.
zip_kind() {
    if zip_names "$1" | grep -qx 'linux-port/PROTECTED'; then echo protected; else echo ordinary; fi
}

# Why a zip given as the protected server's is not one, or nothing: the marker,
# the protected context's Dockerfile - one that compiles nothing - with the
# three binaries and the container's scripts, and not one engine or bot
# source, no overlay, no ordinary build script. A protected update never
# brings the ordinary Dockerfile or a source back.
protected_zip_problem() {
    zip_names "$1" > "$WORK/names" || { echo "its list of files cannot be read"; return 0; }
    grep -qx 'linux-port/PROTECTED' "$WORK/names" || { echo "it has no linux-port/PROTECTED"; return 0; }
    for _must in Dockerfile bin/game bin/db bin/qc scripts/entrypoint.sh; do
        grep -qx "linux-port/docker/game/$_must" "$WORK/names" || { echo "it has no linux-port/docker/game/$_must"; return 0; }
    done
    _bad=$(grep -E '^linux-port/overlays/|^linux-port/docker/game/src/|^linux-port/docker/game/build-deps|\.(c|cc|cpp|cxx|h|hh|hpp|hxx|inl|ipp)$' "$WORK/names" | head -n 1)
    [ -n "$_bad" ] && { echo "it carries $_bad"; return 0; }
    zip_cat "$1" linux-port/docker/game/Dockerfile > "$WORK/Dockerfile.new"
    if grep -qE '^[[:space:]]*FROM[[:space:]]+[^[:space:]]+[[:space:]]+AS[[:space:]]+builder[[:space:]]*$' "$WORK/Dockerfile.new" ||
       grep -qE '^COPY[[:space:]](.*[[:space:]])?src/' "$WORK/Dockerfile.new"; then
        echo "its Dockerfile compiles the engine from sources"
        return 0
    fi
    return 0
}

# The protected context's game data (the launcher's Initialize-M2ProtectedShare):
# the operator's server files, the same in every release, which no update
# carries. A folder that was an ordinary installation keeps them as
# src/serverfiles/share, and every entry share/ lacks is copied from there -
# into a folder beside its place and renamed onto it when whole, so a copy cut
# short leaves nothing that looks complete. PSHARE_MADE names what was made,
# for undo_protected_share; the empty package/ is restore_empty_context_dirs'.
PSHARE_MADE=''
protected_share_complete() {
    [ -f "$COMPOSE_DIR/game/share/CMD" ] && [ -d "$COMPOSE_DIR/game/share/data" ] && [ -d "$COMPOSE_DIR/game/share/locale" ]
}
prepare_protected_share() {
    _pshare="$COMPOSE_DIR/game/share"; _pfrom="$COMPOSE_DIR/game/src/serverfiles/share"
    rm -rf "$_pshare"/*.m2-copy-* 2>/dev/null
    for _pe in CMD data locale; do
        [ -e "$_pshare/$_pe" ] && continue
        [ -e "$_pfrom/$_pe" ] || continue
        if [ ! -d "$_pshare" ]; then
            mkdir -p "$_pshare" || return 1
            PSHARE_MADE="$PSHARE_MADE $_pshare"
        fi
        _ptmp="$_pshare/$_pe.m2-copy-$$"
        if cp -a "$_pfrom/$_pe" "$_ptmp" && mv "$_ptmp" "$_pshare/$_pe"; then
            PSHARE_MADE="$PSHARE_MADE $_pshare/$_pe"
            note "   the protected context's game data: share/$_pe (from src/serverfiles/share)"
        else
            rm -rf "$_ptmp"
            return 1
        fi
    done
    return 0
}
undo_protected_share() {
    for _pm in $PSHARE_MADE; do rm -rf "$_pm"; done
    PSHARE_MADE=''
}

# Which package this folder takes from the manifest, into PKG_*: a protected
# folder "serverProtected" or nothing (the ordinary one would put the engine
# sources and the ordinary Dockerfile over its binaries); an ordinary one
# "serverProtected" once the manifest says the line is protected
# ("protectedFrom") - a migration - and "server" otherwise.
select_package() {
    PKG_BLOCK=server; PKG_KIND=ordinary; PKG_MIGRATE=0; PKG_REFUSAL=''
    PKG_FROM=$(manifest_top "$1" protectedFrom | tr -d ' \r')
    _psealed=$(manifest_field "$1" version serverProtected | tr -d ' \r')
    if is_protected; then
        PKG_BLOCK=serverProtected; PKG_KIND=protected
        [ -n "$_psealed" ] || PKG_REFUSAL="this is the protected server (linux-port/PROTECTED) and the update channel publishes no package for it (serverProtected); the ordinary package carries the engine sources and would break it, so nothing was fetched"
    elif [ -n "$PKG_FROM" ]; then
        PKG_BLOCK=serverProtected; PKG_KIND=protected; PKG_MIGRATE=1
        [ -n "$_psealed" ] || PKG_REFUSAL="the update channel says the server is protected from $PKG_FROM but names no package of it (serverProtected) - the channel's fault; nothing was fetched"
    fi
}

installed_version() { tr -d ' \r\n' < "$ROOT/VERSION" 2>/dev/null || printf 'unknown'; }

# ---- sanity ------------------------------------------------------------------
check_tree() {
    [ -f "$ROOT/VERSION" ] || die "no VERSION in $ROOT -- run this from the server folder (the one with linux-port/ in it)"
    [ -f "$COMPOSE_DIR/docker-compose.yml" ] || die "no linux-port/docker/docker-compose.yml under $ROOT"
    if [ -f "$COMPOSE_DIR/ENGINE" ] && [ "$(tr -d ' \r\n' < "$COMPOSE_DIR/ENGINE")" != "mt2009" ]; then
        die "this folder is not the 2.x (mt2009) line -- its ENGINE marker says $(cat "$COMPOSE_DIR/ENGINE"); the 1.x line updates through installer/install.sh"
    fi
    if [ -d "$ROOT/installer" ] && [ ! -f "$COMPOSE_DIR/ENGINE" ]; then
        die "this looks like a 1.x checkout (installer/ present, no ENGINE marker); this script is for the 2.x package"
    fi
}

# The move onto the protected version is read before anything of it happens:
# ten seconds in the log (the operator, 29 September: "niech kazdy zostanie
# poinformowany zanim zaktualizuje z wersji niezabezpieczonej na
# zabezpieczona"), M2_PROTECTED_NOTICE_SECONDS for the tests. Nothing is
# downloaded yet, so Ctrl+C in them leaves the folder as it was.
protected_notice_wait() {
    _left=${M2_PROTECTED_NOTICE_SECONDS:-10}
    case "$_left" in ''|*[!0-9]*) _left=10 ;; esac
    [ "$_left" -gt 0 ] || return 0
    note "   the switch starts in $_left s - Ctrl+C stops it, nothing has been downloaded yet"
    sleep "$_left"
}

# The package run_update chose, fetched (or taken from M2_UPDATE_ZIP),
# checked and unpacked over the folder: its SHA-256 and VERSION against the
# manifest, what it is by its own files against what this folder takes, the
# protected context's game data before a file lands, the marker last.
fetch_and_unpack() {
    if [ "$PKG_MIGRATE" = 1 ]; then
        note "   from $PKG_FROM the server comes as the protected version (ready-made files, no compiling): this update switches this folder to it - the world and the settings stay, the game data (share/) is copied from src/serverfiles/share, and the old sources stay on the disk, unused"
        protected_notice_wait
    fi
    if [ -n "$_given_zip" ]; then
        step "taking the package $_given_zip (M2_UPDATE_ZIP)"
        cp "$_given_zip" "$WORK/update.zip" || { fail "the package $_given_zip could not be copied"; return 1; }
    else
        step "downloading $(basename "$_url")"
        download "$_url" "$WORK/update.zip" || { fail "the download failed"; return 1; }
    fi
    _got=$(sha256_of "$WORK/update.zip" | tr 'A-F' 'a-f')
    if [ "$_got" != "$_sha" ]; then
        # A tool that read "server" (it knows no other key) and handed that
        # package over: taken when it is the manifest's, and what it is decides
        # below whether this folder may have it.
        _alt=$(manifest_field "$WORK/manifest.json" sha256 server | tr 'A-F' 'a-f')
        if [ -n "$_given_zip" ] && [ "$PKG_BLOCK" != server ] && [ -n "$_alt" ] && [ "$_got" = "$_alt" ]; then
            _ver=$(manifest_field "$WORK/manifest.json" version server)
            note "   the package handed over is the manifest's \"server\" ($_ver)"
        else
            fail "the package's SHA-256 ($_got) is not the manifest's ($_sha)"
            return 1
        fi
    fi
    _zipver=$(zip_version "$WORK/update.zip")
    if [ -n "$_zipver" ] && [ "$_zipver" != "$_ver" ]; then
        fail "the package says version $_zipver and the manifest $_ver -- nothing was unpacked"
        return 1
    fi
    # What the package is, by its own files, against what this folder takes.
    _zkind=$(zip_kind "$WORK/update.zip")
    if [ "$PKG_KIND" = protected ] && [ "$_zkind" != protected ]; then
        fail "the package is the ordinary server's, which carries the engine sources and the ordinary Dockerfile - not for $(is_protected && printf 'a protected folder' || printf 'the move to the protected server'); nothing was unpacked"
        return 1
    fi
    if [ "$PKG_KIND" != protected ] && [ "$_zkind" = protected ]; then
        fail "the package is the protected server's, and the manifest does not send this folder to it (no protectedFrom); nothing was unpacked"
        return 1
    fi
    _skip=''
    if [ "$_zkind" = protected ]; then
        _problem=$(protected_zip_problem "$WORK/update.zip")
        [ -z "$_problem" ] || { fail "the package given as the protected server is not one: $_problem; nothing was unpacked"; return 1; }
        # The game data before a file of the package lands - the slow part,
        # while nothing has changed yet - unless the package brings its own
        # (the migration package the manifest's "server" names).
        if ! grep -qx 'linux-port/docker/game/share/CMD' "$WORK/names"; then
            prepare_protected_share || { undo_protected_share; fail "the game data (share/) could not be copied from src/serverfiles/share; nothing was unpacked"; return 1; }
            protected_share_complete || { undo_protected_share; fail "no game data for the protected context: this folder has no src/serverfiles/share and the package brings no share/ - unpack the full protected package over this folder instead; nothing was unpacked"; return 1; }
        fi
        _skip='linux-port/PROTECTED'
    fi
    step "unpacking $_ver over $ROOT"
    # Before the first file lands, so a VERSION the package writes is never
    # taken for a version that started (PENDING, at run_update). An unpack
    # that fails puts every file back, the marker with them.
    printf 'unpacking %s\n' "$_ver" > "$PENDING" 2>/dev/null || true
    unpack_over "$WORK/update.zip" "$ROOT" "$_skip" || { rm -f "$PENDING"; undo_protected_share; fail "the zip could not be unpacked"; return 1; }
    PSHARE_MADE=''
    if [ -n "$_skip" ]; then
        # Last: the marker that makes this folder a protected one.
        zip_cat "$WORK/update.zip" linux-port/PROTECTED > "$ROOT/linux-port/PROTECTED.m2-update.$$"
        [ -s "$ROOT/linux-port/PROTECTED.m2-update.$$" ] || printf 'Metin2 Singleplayer 2.x - the protected server (wersja chroniona).\n' > "$ROOT/linux-port/PROTECTED.m2-update.$$"
        mv -f "$ROOT/linux-port/PROTECTED.m2-update.$$" "$ROOT/linux-port/PROTECTED" || { fail "linux-port/PROTECTED could not be written"; return 1; }
        [ "$PKG_MIGRATE" = 1 ] && note "   this folder is the protected server now (linux-port/PROTECTED); the old sources stay on the disk, and nothing reads them"
    fi
    return 0
}

# ---- the sequence ------------------------------------------------------------
STEP=0; STEPS=4
STATUS="$SPOOL/update.status"; LOG="$SPOOL/update.log"
WATCHING=0
set_status() {
    [ "$WATCHING" = 1 ] || return 0
    ( umask 007
      { printf 'state=%s\n' "$1"; printf 'time=%s\n' "$(date +%s)"; printf 'step=%s\n' "$STEP"
        printf 'steps=%s\n' "$STEPS"; printf 'message=%s\n' "$2"; } > "$STATUS.new" ) && mv "$STATUS.new" "$STATUS"
    return 0
}
note() { say "$*"; [ "$WATCHING" = 1 ] && printf '%s %s\n' "$(now)" "$*" >> "$LOG" 2>/dev/null; return 0; }
step() { STEP=$((STEP + 1)); note "[$STEP/$STEPS] $*"; set_status running "$*"; }
fail() { note "FAILED: $*"; note "   nothing was removed; the server keeps running the version it had"; set_status failed "$1"; return 1; }

# The containers take their clock's zone from M2_TZ, and .env.example has
# always said UTC: a Polish player's panel two hours behind the clock of the
# machine it runs on (hunmar, 14 September). Run here on the host, the host's
# zone is known, so the example's UTC is replaced once and M2_TZ_DEFAULTED
# records it - a zone set afterwards, UTC included, is left as it is. Inside
# the updater container the host's zone cannot be seen, and nothing changes.
migrate_timezone() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    [ -f /.dockerenv ] && return 0
    grep -q '^M2_TZ_DEFAULTED=' "$_env" && return 0
    _cur=$(kv "$_env" M2_TZ | tr -d ' \r')
    _zone=""
    if [ -z "$_cur" ] || [ "$_cur" = UTC ]; then
        if have timedatectl; then _zone=$(timedatectl show -p Timezone --value 2>/dev/null); fi
        if [ -z "$_zone" ] && [ -f /etc/timezone ]; then _zone=$(head -n 1 /etc/timezone | tr -d ' \r'); fi
        if [ -z "$_zone" ] && [ -L /etc/localtime ]; then _zone=$(readlink /etc/localtime | sed 's|.*zoneinfo/||'); fi
        case "$_zone" in
            */*|UTC) ;;
            *) return 0 ;;
        esac
    fi
    [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
    if [ -n "$_zone" ]; then
        if grep -q '^M2_TZ=' "$_env"; then
            sed -i "s|^M2_TZ=.*|M2_TZ=$_zone|" "$_env"
        else
            printf 'M2_TZ=%s\n' "$_zone" >> "$_env"
        fi
        note "   the server's clock zone: M2_TZ=$_zone (this machine's own)"
    fi
    printf 'M2_TZ_DEFAULTED=1\n' >> "$_env"
}

# Split puts each kingdom on its own core and no bot can cross between them, so
# Shinsoo and Jinno stop at about thirty-six; unified has been the switch out of
# that since 2.0.30 and hardly anybody knew of it. Flipped exactly once, the way
# the three kingdoms were - unless this world asks for more bots than one core
# was measured to carry (9.4 s of every 60 at 1500), where split stays.
migrate_world_layout() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    grep -q '^M2_PLAYERBOT_WORLD_LAYOUT_DEFAULTED=' "$_env" && return 0
    # How big this world is. Since 2.0.83 an operator may ask per kingdom
    # instead of once, and then PLAYERBOT_AUTOSPAWN_COUNT says nothing about
    # the size - three times seven hundred is the world one core would carry.
    if [ "$(kv "$_env" PLAYERBOT_AUTOSPAWN_PER_KINGDOM | tr -d ' \r')" = 1 ]; then
        _bots=0
        for _k in PLAYERBOT_AUTOSPAWN_SHINSOO PLAYERBOT_AUTOSPAWN_CHUNJO PLAYERBOT_AUTOSPAWN_JINNO; do
            _one=$(kv "$_env" "$_k" | tr -d ' \r')
            case "$_one" in
                ''|*[!0-9]*) _one=0 ;;
            esac
            _bots=$((_bots + _one))
        done
    else
        _bots=$(kv "$_env" PLAYERBOT_AUTOSPAWN_COUNT | tr -d ' \r')
        case "$_bots" in
            ''|*[!0-9]*) _bots=0 ;;
        esac
    fi
    [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
    if [ "$_bots" -gt 1500 ]; then
        note "   the world layout stays split: this world asks for $_bots bots"
        printf 'M2_PLAYERBOT_WORLD_LAYOUT_DEFAULTED=1\n' >> "$_env"
        return 0
    fi
    if grep -q '^M2_PLAYERBOT_WORLD_LAYOUT=' "$_env"; then
        sed -i 's|^M2_PLAYERBOT_WORLD_LAYOUT=.*|M2_PLAYERBOT_WORLD_LAYOUT=unified|' "$_env"
    else
        printf 'M2_PLAYERBOT_WORLD_LAYOUT=unified\n' >> "$_env"
    fi
    note "   the world layout: M2_PLAYERBOT_WORLD_LAYOUT=unified (every kingdom reaches the frontier)"
    printf 'M2_PLAYERBOT_WORLD_LAYOUT_DEFAULTED=1\n' >> "$_env"
}

# Every 2.x world is meant to run all three kingdoms ("istotne, by tak bylo u
# kazdego"), and a .env is written once and kept: a Linux install made before
# 2.0.8 carries M2_PLAYERBOT_KINGDOMS=0 and stayed a Chunjo-only world for
# good, because only the Windows launcher ever flipped it
# (Assert-KingdomsDefault in start-server.ps1). Flipped here exactly once too;
# an operator who sets 0 again afterwards keeps 0.
migrate_kingdoms() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    grep -q '^M2_PLAYERBOT_KINGDOMS_DEFAULTED=' "$_env" && return 0
    [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
    if grep -q '^M2_PLAYERBOT_KINGDOMS=' "$_env"; then
        if [ "$(kv "$_env" M2_PLAYERBOT_KINGDOMS | tr -d ' \r')" != 1 ]; then
            sed -i 's|^M2_PLAYERBOT_KINGDOMS=.*|M2_PLAYERBOT_KINGDOMS=1|' "$_env"
            note "   three kingdoms: M2_PLAYERBOT_KINGDOMS=1 (Shinsoo, Chunjo and Jinno; the migrator seeds the two new ones on this start)"
        fi
    else
        printf 'M2_PLAYERBOT_KINGDOMS=1\n' >> "$_env"
    fi
    printf 'M2_PLAYERBOT_KINGDOMS_DEFAULTED=1\n' >> "$_env"
}

# 2.2.11 dropped a Blessing Scroll from one Metin stone in twenty, and
# Iwakura's answer the same evening was one in a hundred for the test. The
# 2.2.11 value is in every .env add_missing_env_keys gave the key to, where a
# new default never reaches, so 50 becomes 10 here, once; any other value is
# somebody's choice and stays.
migrate_blessing_scroll() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    grep -q '^M2_BLESSING_SCROLL_STONE_PERMILLE_DEFAULTED=' "$_env" && return 0
    [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
    if [ "$(kv "$_env" M2_BLESSING_SCROLL_STONE_PERMILLE | tr -d ' \r')" = 50 ]; then
        sed -i 's|^M2_BLESSING_SCROLL_STONE_PERMILLE=.*|M2_BLESSING_SCROLL_STONE_PERMILLE=10|' "$_env"
        note "   Blessing Scrolls from Metins: M2_BLESSING_SCROLL_STONE_PERMILLE=10 (1%; 2.2.11 had 5%)"
    fi
    printf 'M2_BLESSING_SCROLL_STONE_PERMILLE_DEFAULTED=1\n' >> "$_env"
}

# Channel N listens on 13000+10*(N-1)..+2 inside the container, and compose
# publishes M2_GAME_PORT_RANGE onto M2_GAME_CONTAINER_PORT_RANGE - so with the
# second channel on and the range left at 13000-13002 the cores are up, the
# bots play on CH2 and nobody outside the machine can reach it. Only the
# Windows launcher ever widened it, so a Linux host, or anyone who switched the
# channel on in the panel, had CH2 running and unreachable: "Boty graly na ch2
# lecz ja nie moglem sie logowac" (GoracyDelfin, 19 September), fixed by hand
# in .env. The wish the panel writes lives on a volume, so it is read from the
# running container when there is one; .env alone answers otherwise.
#
# The channels that run are the entrypoint's: M2_CHANNELS, raised to two for
# the second channel and to three or four for the fresh cohort of channels 3
# and 4 (M2_PLAYERBOT_FRESH_CHANNELS) - so a world whose operator set
# M2_CHANNELS=4 by hand keeps its ports, which the old two-way answer took
# back to one channel's at every update. The panel's wish wins when it is
# newer than .env's own moment (M2_PLAYERBOT_CH2_SET_AT), as it does in the
# entrypoint, and a wish that does not name the fresh channels leaves .env's.
sync_channel_ports() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    _ch2=$(kv "$_env" M2_PLAYERBOT_CH2 | tr -d ' \r')
    _fresh=$(kv "$_env" M2_PLAYERBOT_FRESH_CHANNELS | tr -d ' \r')
    _channels=$(kv "$_env" M2_CHANNELS | tr -d ' \r')
    _env_at=$(kv "$_env" M2_PLAYERBOT_CH2_SET_AT | tr -d ' \r')
    case "$_env_at" in
        ''|*[!0-9]*) _env_at=0 ;;
    esac
    _wishes=$( (cd "$COMPOSE_DIR" && compose exec -T game cat /opt/m2spool/channels.wanted) 2>/dev/null |
        tr -d ' \r')
    _wish=$(printf '%s\n' "$_wishes" | sed -n 's/^CH2=//p' | head -n 1)
    _wish_fresh=$(printf '%s\n' "$_wishes" | sed -n 's/^FRESH=//p' | head -n 1)
    _wish_at=$(printf '%s\n' "$_wishes" | sed -n 's/^SET_AT=//p' | head -n 1)
    case "$_wish_at" in
        ''|*[!0-9]*) _wish_at=0 ;;
    esac
    case "$_wish" in
        0|1)
            if [ "$_wish_at" -gt "$_env_at" ]; then
                _ch2="$_wish"
                case "$_wish_fresh" in
                    0|1|2) _fresh="$_wish_fresh" ;;
                esac
            fi
            ;;
    esac
    _need=1
    case "$_channels" in
        2|3|4) _need="$_channels" ;;
    esac
    # The first channel alone (M2_ONLY_CH1), as the entrypoint decides it.
    if [ "$(kv "$_env" M2_ONLY_CH1 | tr -d ' \r')" = 1 ]; then
        _ch2=0
        _fresh=0
        _need=1
    fi
    if [ "$_ch2" = 1 ] && [ "$_need" -lt 2 ]; then
        _need=2
    fi
    case "$_fresh" in
        1|2)
            if [ "$_need" -lt $((2 + _fresh)) ]; then
                _need=$((2 + _fresh))
            fi
            ;;
    esac
    _want=13000-$((13000 + 10 * (_need - 1) + 2))
    _changed=0
    for _key in M2_GAME_PORT_RANGE M2_GAME_CONTAINER_PORT_RANGE; do
        _cur=$(kv "$_env" "$_key" | tr -d ' \r')
        [ "$_cur" = "$_want" ] && continue
        [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
        if grep -q "^$_key=" "$_env"; then
            sed -i "s|^$_key=.*|$_key=$_want|" "$_env"
        else
            printf '%s=%s\n' "$_key" "$_want" >> "$_env"
        fi
        _changed=1
    done
    [ "$_changed" = 1 ] && note "   the channels' ports: $_want ($_need channel(s), second channel $([ "$_ch2" = 1 ] && echo on || echo off))"
    return 0
}

# A new key in .env.example reaches nobody who already installed: .env is
# written at install and never rewritten, and only the Windows launcher
# (Add-MissingDotEnvKeys) ever appended the keys a release added - a Linux
# host updated by this script had no M2_DIFFICULTY and no wait hours after
# 2.0.57 (GoracyDelfin, 17 September). Every KEY=value line of the example
# whose key .env does not carry is appended with the example's value - only
# the keys named below, whose example value is the compose default (an
# absent key already meant that), never a password, a port or an address;
# a key already there, empty included, is the operator's and is left alone.
ENV_KEYS_FROM_EXAMPLE="M2_DIFFICULTY M2_BIOLOGIST_WAIT_HOURS M2_HORSE_WAIT_HOURS M2_BOOK_WAIT_HOURS M2_BOT_BOOK_WAIT_HOURS M2_EXCHANGE_DUST_CHANCE M2_EXCHANGE_PARCHMENT_CHANCE M2_EXCHANGE_MATERIAL_CHANCE PLAYERBOT_SPAWN_WINDOW_MINUTES PLAYERBOT_LATE_JOINERS PLAYERBOT_LATE_JOIN_HOURS PLAYERBOT_MEDAL_DROPPERS PLAYERBOT_MEDAL_DROPPER_LEVEL M2_MOONLIGHT_CHEST_PERMILLE M2_MOONLIGHT_CHEST_STONE_PERMILLE M2_BLESSING_SCROLL_STONE_PERMILLE M2_PLAYERBOT_WORLD_LAYOUT PLAYERBOT_AUTOSPAWN_PER_KINGDOM PLAYERBOT_AUTOSPAWN_SHINSOO PLAYERBOT_AUTOSPAWN_CHUNJO PLAYERBOT_AUTOSPAWN_JINNO M2_PLAYERBOT_CH2 PLAYERBOT_CH2_SHARE M2_PLAYERBOT_CH2_SET_AT M2_ONLY_CH1 M2_PLAYERBOT_FRESH_CHANNELS PLAYERBOT_FRESH_COUNT M2_RATE_EXP M2_RATE_DROP M2_RATE_YANG M2_PLAYERBOT_START_HELD M2_STARTER_CHEST M2_STARTER_GLOVE M2_AUTOHUNT M2_SIDEKICK M2_SIDEKICK_PLAY M2_SIDEKICK_OFFLINE M2_SIDEKICK_GATHER M2_SIDEKICK_TRADE M2_SIDEKICK_CRAFT M2_AUTOHUNT_ITEM M2_AUTOHUNT_FISHING M2_FLEA_MARKET M2_MONSTER_HP M2_DROP_BONUS_PCT M2_DROP_LEVEL_FLOOR_PCT M2_MOVE_SPEED_PCT M2_STARTER_KIT M2_SKIP_HORSE_QUESTS M2_HORSE_MEDAL_QUICK M2_HORSE_MEDAL_QUICK_HOURS M2_DRAGON_SOUL M2_UNIQUE70_BONUS M2_YANG_TO_PURSE M2_RANGED_MOBS_CLOSE M2_CASTERS_CLOSE M2_RANGED_BOSSES_CLOSE M2_SKILL_STUCK_17 M2_BERAN M2_PERSON_SHOP_PAGES M2_DS_EYES_PER_DAY M2_EXTRA_DS_DROP M2_EXTRA_COUPON_DROP M2_EXTRA_WHEEL_TICKET_DROP M2_EXTRA_WHEEL_TICKET_BOT_DROP M2_CASUAL_SHOP M2_ITEMSHOP_PRICE_PCT M2_PLAYERBOT_NAME_LANGUAGE M2_DB_ITEM_META_KEEP_DAYS M2_DB_LOG_KEEP_DAYS"
add_missing_env_keys() {
    _env="$COMPOSE_DIR/.env"
    _ex="$COMPOSE_DIR/.env.example"
    [ -f "$_env" ] && [ -f "$_ex" ] || return 0
    # The keys the update.sh on the disk names, which after an unpack is the
    # release's: the shell read this one whole before the package replaced
    # it, so the list in this process is the last release's, and a key a
    # release added reached .env only at the update after it - a VPS updated
    # from 2.2.42 straight to 2.2.45 had no M2_EXCHANGE_*_CHANCE (blipu, 30
    # September). Run alone (`env') it reads itself.
    _keys=$(tr -d '\r' < "$HERE/update.sh" 2>/dev/null | sed -n 's/^ENV_KEYS_FROM_EXAMPLE="\([^"]*\)".*$/\1/p' | head -n 1)
    [ -n "$_keys" ] || _keys=$ENV_KEYS_FROM_EXAMPLE
    _added=""
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line=$(printf '%s' "$_line" | tr -d '\r')
        case "$_line" in
            [A-Z_0-9]*=*) ;;
            *) continue ;;
        esac
        _key=${_line%%=*}
        case " $_keys " in
            *" $_key "*) ;;
            *) continue ;;
        esac
        grep -q "^$_key=" "$_env" && continue
        [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
        printf '%s\n' "$_line" >> "$_env"
        _added="$_added $_key"
    done < "$_ex"
    [ -n "$_added" ] && note "   new .env keys, at the example's defaults:$_added"
    return 0
}

# The panel's build context is staged from files/ on the player's machine: the
# Windows launcher does it before every build (Sync-M2PlayerbotOverlay), and
# nothing did it here. The panel's Dockerfile COPYs schema/ and app/, so a
# Linux install built from the package alone stopped at "/schema: not found"
# and the whole compose build was cancelled with it (DUDU's VPS, 18 September).
# The same list as the launcher's; `sh update.sh stage' runs it alone.
restore_empty_context_dirs() {
    # share/package is empty on every install of both lines and the game
    # Dockerfile COPYs it all the same, so a tree whose unpacking dropped the
    # bare directory entry - git cannot carry one either - fails the build at
    # "failed to compute cache key" (dekri, 20 September, on Windows). Make it
    # rather than let the build die over a directory with nothing in it. A
    # protected context keeps its share/ at its own top.
    _empty="$COMPOSE_DIR/game/src/serverfiles/share/package"
    is_protected && _empty="$COMPOSE_DIR/game/share/package"
    for d in "$_empty"; do
        [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || true
    done
}

stage_panel_context() {
    _panel="$COMPOSE_DIR/panel"
    [ -d "$_panel" ] || return 0
    mkdir -p "$_panel/app" "$_panel/schema" || return 1
    # The advanced panel's own build context wants the same thing, and until
    # 2.0.90 nothing on Linux put it there: its Dockerfile tolerates the file
    # being absent now, but a panel that says "dev" instead of a version is
    # still a panel nobody can tell is behind.
    if [ -d "$COMPOSE_DIR/seban-panel" ] && [ -f "$ROOT/VERSION" ]; then
        cp -a "$ROOT/VERSION" "$COMPOSE_DIR/seban-panel/VERSION" 2>/dev/null || true
    fi
    if [ -d "$COMPOSE_DIR/seban-panel" ] && [ -f "$ROOT/files/playerbot_map_views.py" ]; then
        cp -f "$ROOT/files/playerbot_map_views.py" "$COMPOSE_DIR/seban-panel/" || return 1
    fi
    for _pair in "VERSION:app/VERSION" "CHANGELOG.md:app/CHANGELOG.md" \
            "files/admin_panel.py:app/admin_panel.py" "files/items.json:app/items.json" \
            "files/m2_theme.py:app/m2_theme.py" \
            "files/front_page.py:app/front_page.py" \
            "files/drop_tables.py:app/drop_tables.py" \
            "files/hexagonal_events.py:app/hexagonal_events.py" \
            "files/hexagonal_catalog.json:app/hexagonal_catalog.json" \
            "files/quest_admin_web.py:app/quest_admin_web.py" \
            "files/bot_editor.py:app/bot_editor.py" \
            "files/playerbot_world_settings.py:app/playerbot_world_settings.py" \
            "files/playerbot_map_views.py:app/playerbot_map_views.py" \
            "files/quest_catalog.json:app/quest_catalog.json" \
            "files/skill_proto_rules.json:app/skill_proto_rules.json" \
            "files/skill_catalogue_data.json:app/skill_catalogue_data.json" \
            "files/skill_defaults.json:app/skill_defaults.json" \
            "files/skill_native_effects.py:app/skill_native_effects.py" \
            "files/skill_tooltips.py:app/skill_tooltips.py" \
            "files/client_mount_support.ps1:app/client_mount_support.ps1" \
            "files/panel_requirements.txt:app/panel_requirements.txt" \
            "files/translation_contract.py:app/translation_contract.py" \
            "files/translation_catalogs.py:app/translation_catalogs.py" \
            "files/client_protos.py:app/client_protos.py" \
            "files/client_protos_install.ps1:app/client_protos_install.ps1" \
            "files/english_names.py:app/english_names.py" \
            "files/playerbot_names_en.tsv:app/playerbot_names_en.tsv" \
            "files/client_base/gamedata.index:app/client_base/gamedata.index" \
            "files/client_base/gamedata.data:app/client_base/gamedata.data" \
            "files/client_base/base.json:app/client_base/base.json" \
            "files/favicon.png:app/favicon.png" \
            "files/web_admin_schema.sql:schema/web_admin_schema.sql"; do
        _from="$ROOT/${_pair%%:*}"
        [ -f "$_from" ] || continue
        mkdir -p "$(dirname "$_panel/${_pair#*:}")" || return 1
        cp -f "$_from" "$_panel/${_pair#*:}" || return 1
    done
    if [ -d "$ROOT/files/static" ]; then
        mkdir -p "$_panel/app/static" || return 1
        cp -R "$ROOT/files/static/." "$_panel/app/static/" || return 1
    fi
    if [ -d "$ROOT/files/client_mount_support" ]; then
        cp -a "$ROOT/files/client_mount_support" "$_panel/app/" || return 1
    fi
    if [ -d "$ROOT/files/editsql" ]; then
        mkdir -p "$_panel/app/editsql" || return 1
        cp -f "$ROOT/files/editsql/"*.py "$_panel/app/editsql/" || return 1
    fi
    # The market preview (Iwakura's Patch 12, point 1), a package like the editor.
    if [ -d "$ROOT/files/market_preview" ]; then
        mkdir -p "$_panel/app/market_preview" || return 1
        cp -f "$ROOT/files/market_preview/"*.py "$_panel/app/market_preview/" || return 1
    fi
    return 0
}

# M2_TRUST_PROXY=1 tells the panel to take a visitor's address from the
# X-Forwarded-For header, which is right behind a reverse proxy and nowhere
# else: on a panel anybody can reach directly it lets every visitor name their
# own address, and the passphrase lockout and the other per-address limits
# count per address (Onurcan's report, 11 November). A panel published past
# the loopback address with no proxy named is that arrangement, so the word is
# taken back here - never a secret, a port or an address, only this switch -
# and the panel keeps its passphrase: on this line no M2_PANEL_LOCAL_ONLY at
# all would open it, where M2_TRUST_PROXY=1 had kept it closed. An operator
# whose proxy does sit in front names it in M2_PANEL_TRUSTED_PROXY, and then
# nothing here is touched. The panel's own entrypoint refuses the same
# arrangement at every start; this keeps .env saying what the panel does.
migrate_proxy_trust() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    case "$(kv "$_env" M2_TRUST_PROXY | tr -d ' \r')" in
        1|true|yes|on|TRUE|YES|ON) ;;
        *) return 0 ;;
    esac
    [ -z "$(kv "$_env" M2_PANEL_TRUSTED_PROXY | tr -d ' \r')" ] || return 0
    _bind=$(kv "$_env" M2_PANEL_BIND_ADDRESS | tr -d ' \r')
    [ -n "$_bind" ] || _bind=$(kv "$_env" M2_HOST_BIND_ADDRESS | tr -d ' \r')
    case "$_bind" in
        127.0.0.1|localhost|::1) return 0 ;;
    esac
    sed -i 's|^M2_TRUST_PROXY=.*|M2_TRUST_PROXY=0|' "$_env"
    if [ -z "$(kv "$_env" M2_PANEL_LOCAL_ONLY | tr -d ' \r')" ]; then
        if grep -q '^M2_PANEL_LOCAL_ONLY=' "$_env"; then
            sed -i 's|^M2_PANEL_LOCAL_ONLY=.*|M2_PANEL_LOCAL_ONLY=0|' "$_env"
        else
            [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
            printf 'M2_PANEL_LOCAL_ONLY=0\n' >> "$_env"
        fi
    fi
    note "   the panel is published on ${_bind:-0.0.0.0} with no reverse proxy named: M2_TRUST_PROXY=0, and it keeps its passphrase (M2_PANEL_LOCAL_ONLY=0). Behind a proxy of your own, set M2_PANEL_TRUSTED_PROXY to its address and M2_TRUST_PROXY=1 again"
}

# The panels published past the loopback address (Tieru, 12 November). Until
# this release a 2.x panel with no M2_PANEL_LOCAL_ONLY asked for no passphrase
# on any address, the advanced panel (7790) started with its protection off,
# and the ItemShop (7791) believed the game's link, which the stock core signs
# with a key every copy of the engine has - and .env.example published all
# three on 0.0.0.0, so a server made by hand from the example had all of that
# open. The new images close it by themselves, whatever .env says: a panel on
# another address than 127.0.0.1 asks for its passphrase. This says so where
# the operator reads it, once (M2_PANEL_EXPOSURE_NOTED, the way the other
# once-only steps mark themselves), and writes the one line that keeps .env
# saying what the classic panel now does - M2_PANEL_LOCAL_ONLY=0 where there
# was none. Never a password, a port or an address: a published panel stays
# published. A line that contradicts the address (M2_PANEL_LOCAL_ONLY=1) is
# the operator's and stays, and is named at every update, because the panel
# no longer does what it says. A world on 127.0.0.1 (the launcher's,
# vps-install.sh's) is told nothing and nothing of it changes.
migrate_panel_exposure() {
    _env="$COMPOSE_DIR/.env"
    [ -f "$_env" ] || return 0
    _bind=$(kv "$_env" M2_PANEL_BIND_ADDRESS | tr -d ' \r')
    [ -n "$_bind" ] || _bind=$(kv "$_env" M2_HOST_BIND_ADDRESS | tr -d ' \r')
    case "$_bind" in
        127.0.0.1|localhost|::1) return 0 ;;
    esac
    _shown=${_bind:-0.0.0.0}
    _local=$(kv "$_env" M2_PANEL_LOCAL_ONLY | tr -d ' \r')
    case "$_local" in
        ""|0|false|no|off|FALSE|NO|OFF) ;;
        *) note "   WARNING: M2_PANEL_LOCAL_ONLY=$_local, but the panels are published on $_shown: the classic panel (7788) asks for its passphrase there all the same. The open panel is for 127.0.0.1 (M2_PANEL_BIND_ADDRESS) only" ;;
    esac
    [ -z "$(kv "$_env" M2_PANEL_EXPOSURE_NOTED | tr -d ' \r')" ] || return 0
    if [ -z "$_local" ]; then
        if grep -q '^M2_PANEL_LOCAL_ONLY=' "$_env"; then
            sed -i 's|^M2_PANEL_LOCAL_ONLY=.*|M2_PANEL_LOCAL_ONLY=0|' "$_env"
        else
            [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
            printf 'M2_PANEL_LOCAL_ONLY=0\n' >> "$_env"
        fi
        note "   WARNING: the panels are published on $_shown, and until now the classic panel (7788) asked for no passphrase there. From this version on it asks (M2_PANEL_LOCAL_ONLY=0 written to .env)"
        note "   its passphrase is the one it was first started with; to set a new one put it in M2_PANEL_PASSWORD in .env, then: docker compose exec panel rm /usr/local/etc/m2panel.conf && docker compose up -d --force-recreate panel"
    fi
    _seban=$(kv "$_env" M2_SEBAN_PANEL_PASSWORD | tr -d '\r')
    [ -n "$_seban" ] || _seban=$(kv "$_env" M2_PANEL_PASSWORD | tr -d '\r')
    if [ -n "$_seban" ]; then
        note "   the advanced panel (7790) on $_shown asks for a password from this version on, also while its own protection is off: M2_SEBAN_PANEL_PASSWORD, else M2_PANEL_PASSWORD, from .env"
    else
        note "   WARNING: the advanced panel (7790) on $_shown asks for a password from this version on, also while its own protection is off, and .env has none (M2_SEBAN_PANEL_PASSWORD or M2_PANEL_PASSWORD): nobody can log in to it until one is set"
    fi
    case "$(kv "$_env" M2_MALL_SAS_KEY | tr -d ' \r')" in
        ""|GF9001)
            note "   the ItemShop (7791) on $_shown no longer logs a player in by the game's link (the stock core signs it with a key that is no secret): its login form asks for the game account. On 127.0.0.1 the link works as before"
            ;;
    esac
    note "   to keep the panels to this machine instead: M2_PANEL_BIND_ADDRESS=127.0.0.1 in .env and an SSH tunnel (what vps-install.sh sets up)"
    [ -n "$(tail -c 1 "$_env")" ] && printf '\n' >> "$_env"
    if grep -q '^M2_PANEL_EXPOSURE_NOTED=' "$_env"; then
        sed -i 's|^M2_PANEL_EXPOSURE_NOTED=.*|M2_PANEL_EXPOSURE_NOTED=1|' "$_env"
    else
        printf 'M2_PANEL_EXPOSURE_NOTED=1\n' >> "$_env"
    fi
}

# What an update does to .env once the new files are in place, in this order.
# `sh update.sh env' runs it alone: vps-install.sh does when it installs over
# a world that already has an .env - the launcher's "install" over an older
# world on a VPS, a protected folder among them - so a new key, the channels'
# ports and the once-only flips reach that world as they reach an updated one.
migrate_env() {
    migrate_timezone
    add_missing_env_keys
    # Before the layout, which reads the kingdoms' own counts.
    migrate_kingdoms
    # After the keys, so a world that had no layout line at all gets the
    # example's and then this.
    migrate_world_layout
    # After the keys too: a world that never had the line gets the example's.
    migrate_blessing_scroll
    # A switch only, and only towards the safer answer.
    migrate_proxy_trust
    # After it, which may already have written the passphrase's line.
    migrate_panel_exposure
    # Before compose, because a published port range only changes at a recreate.
    sync_channel_ports
}

# Every update rebuilds the images with `compose up --build', and nothing ever
# took the old ones away: the image a rebuild replaces stays on the disk
# untagged, and the build cache grows with it, one update after another. On a
# small VPS that was some twenty gigabytes "during the update", and a disk so
# full MariaDB would not start again (Ziolek, OVH, 8 October; he asked for an
# update "without the backup", but this update makes none - what filled his
# disk was Docker's leftovers). So the update looks at the free space before
# it fetches anything, and once the new version runs it prunes what the
# rebuild left. Never a volume: the world lives in the volumes, and the prune
# here is images and build cache only.
UPDATE_MIN_FREE_MB=${M2_UPDATE_MIN_FREE_MB:-3072}
free_mb_of() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }'; }
docker_root_dir() {
    # Inside the updater container a path on the host means nothing here.
    [ -f /.dockerenv ] && return 0
    if [ "$M2_CONTAINER_RUNTIME" = podman ]; then
        podman info --format '{{.Store.GraphRoot}}' 2>/dev/null | head -n 1
    else
        docker info --format '{{.DockerRootDir}}' 2>/dev/null | head -n 1
    fi
}
prune_docker_leftovers() {
    [ "${M2_UPDATE_PRUNE:-1}" = 0 ] && return 0
    if [ "$M2_CONTAINER_RUNTIME" = podman ]; then
        _freed=$(podman image prune -f 2>/dev/null | sed -n 's/^Total reclaimed space: *//p' | tr '\n' ' ')
    else
        _freed=$( { docker image prune -f; docker builder prune -f; } 2>/dev/null | sed -n 's/^Total reclaimed space: *//p' | tr '\n' ' ')
    fi
    note "   old images and build cache removed (images and cache only, the volumes are untouched): ${_freed:-nothing to free}"
    return 0
}
low_space_on() {
    _low=""
    for _p in "$ROOT" ${1:+"$1"}; do
        _mb=$(free_mb_of "$_p")
        case "$_mb" in ''|*[!0-9]*) continue ;; esac
        [ "$_mb" -lt "$UPDATE_MIN_FREE_MB" ] && _low="$_low $_p: $_mb MB"
    done
    printf '%s' "$_low"
}
check_free_space() {
    _dir=$(docker_root_dir)
    _low=$(low_space_on "$_dir")
    [ -z "$_low" ] && return 0
    note "   little free disk space ($_low; an update needs about $UPDATE_MIN_FREE_MB MB) - removing old images and build cache first"
    prune_docker_leftovers
    _low=$(low_space_on "$_dir")
    [ -z "$_low" ] && return 0
    fail "not enough free disk space ($_low; the update needs about $UPDATE_MIN_FREE_MB MB) - free some or grow the disk, then run the update again; 'docker system df' shows what Docker keeps, and never remove its volumes"
    return 1
}

# The build's Ubuntu mirror. The compose files build the images through
# ubuntu.task.gda.pl unless .env names another one (M2_APT_MIRROR), and from
# Kordyl13's VPS (3 November, 2.2.138) that host timed out at every
# connection: "[game quests 3/7]" got no package index, found no libc6:i386,
# and the update stopped. The Windows launcher builds once more through
# archive.ubuntu.com for exactly that failure (Invoke-M2DockerCompose,
# issue #341); the VPS builds here, so the same one retry is made here: only
# for the factory default (no M2_APT_MIRROR in this process or in .env, no
# compose override or other compose file), only when the build's output shows
# that host failing and the package install giving up, never for a signature,
# clock or disk fault, and with M2_APT_MIRROR set in this process alone - .env
# is not touched. An image whose own m2-apt-update already fell back
# (M2_APT_FALLBACK) tried the official archive itself: no second build then.
APT_DEFAULT_MIRROR_HOST=ubuntu.task.gda.pl
APT_FALLBACK_MIRROR=http://archive.ubuntu.com/ubuntu/
BUILD_OUT=$WORK_BASE/.m2-build.$$.log

apt_mirror_is_default() {
    [ -z "${M2_APT_MIRROR:-}" ] || return 1
    [ -z "${COMPOSE_FILE:-}${COMPOSE_ENV_FILES:-}${COMPOSE_DISABLE_ENV_FILE:-}" ] || return 1
    grep -qF 'APT_MIRROR: "${M2_APT_MIRROR:-http://ubuntu.task.gda.pl/ubuntu/}"' "$COMPOSE_DIR/docker-compose.yml" 2>/dev/null || return 1
    for _cf in docker-compose.override.yml docker-compose.override.yaml compose.override.yml compose.override.yaml compose.yaml compose.yml docker-compose.yaml; do
        [ -e "$COMPOSE_DIR/$_cf" ] && return 1
    done
    [ -f "$COMPOSE_DIR/.env" ] || return 0
    _envk=$(tr -d '\r' < "$COMPOSE_DIR/.env" | grep -E '^[[:space:]]*(export[[:space:]]+)?(M2_APT_MIRROR|COMPOSE_FILE|COMPOSE_ENV_FILES|COMPOSE_DISABLE_ENV_FILE)[[:space:]]*(=|$)')
    [ -n "$_envk" ] || return 0
    # One plain empty M2_APT_MIRROR= line (the example's) is the default;
    # anything else - a value, an export, two lines, a COMPOSE_ key - is not.
    [ "$(printf '%s\n' "$_envk" | wc -l | tr -d ' ')" = 1 ] || return 1
    printf '%s\n' "$_envk" | grep -Eq "^[[:space:]]*M2_APT_MIRROR[[:space:]]*=[[:space:]]*(\"\"|''|)[[:space:]]*(#.*)?\$"
}

apt_default_mirror_failed() { # FILE: the build's output
    grep -q 'M2_APT_FALLBACK:' "$1" && return 1
    grep -Eqi 'NO_PUBKEY|BADSIG|EXPKEYSIG|GPG error:|invalid signature|clearsigned file|signatures couldn.t be verified|is not valid yet|Release file.*expired|read-only file system|no space left on device|input/output error' "$1" && return 1
    _h=$(printf '%s' "$APT_DEFAULT_MIRROR_HOST" | sed 's/\./\\./g')
    grep -Eq "Failed to fetch https?://$_h/ubuntu/dists/|(Could not connect|Unable to connect|Failed to connect) to $_h|(Temporary failure resolving|Could not resolve) .$_h" "$1" || return 1
    grep -Eq 'Unable to locate package|exit code: 100' "$1"
}

# compose_build [stop]: `docker compose up -d --build' in linux-port/docker
# (`stop' takes the game down first), its output on stdout as before and in
# BUILD_OUT for the mirror's one retry; the code of the last build.
compose_build() {
    : > "$BUILD_OUT" 2>/dev/null || BUILD_OUT=${TMPDIR:-/tmp}/m2-build.$$.log
    { ( cd "$COMPOSE_DIR" && { [ "${1:-}" != stop ] || compose stop game; } && compose up -d --build mariadb game ) 2>&1
      printf '%s\n' "$?" > "$BUILD_OUT.rc"; } | tee "$BUILD_OUT"
    _brc=$(cat "$BUILD_OUT.rc" 2>/dev/null)
    case "$_brc" in ''|*[!0-9]*) _brc=1 ;; esac
    # 130/137/143: the build was stopped, not refused by a mirror.
    if [ "$_brc" -ne 0 ] && [ "$_brc" -ne 130 ] && [ "$_brc" -ne 137 ] && [ "$_brc" -ne 143 ] \
        && apt_default_mirror_failed "$BUILD_OUT" && apt_mirror_is_default; then
        say "no package index from the default Ubuntu mirror ($APT_DEFAULT_MIRROR_HOST) - building once more through archive.ubuntu.com; .env is not changed (M2_APT_MIRROR there picks another mirror for good)"
        { ( cd "$COMPOSE_DIR" && M2_APT_MIRROR=$APT_FALLBACK_MIRROR compose up -d --build mariadb game ) 2>&1
          printf '%s\n' "$?" > "$BUILD_OUT.rc"; } | tee "$BUILD_OUT"
        _brc=$(cat "$BUILD_OUT.rc" 2>/dev/null)
        case "$_brc" in ''|*[!0-9]*) _brc=1 ;; esac
    fi
    rm -f "$BUILD_OUT" "$BUILD_OUT.rc"
    return "$_brc"
}

# What an update cut off before its own cleanup left behind: the work folders
# of the updates before this one, in /tmp (in RAM where /tmp is a tmpfs:
# IRON's broken download still held 109 MB of a 7.7 GB VPS an hour later),
# and ours on the disk, each named by the pid of a process that is gone. One
# on the disk is left for twelve hours after it was last written, because
# from inside the updater container no pid of the host is alive, and an
# ordinary build can run for a long time.
sweep_stale_work() {
    [ -d /proc/self ] || return 0
    for _sw in "${TMPDIR:-/tmp}"/m2-update.* "$WORK_BASE"/.m2-update.*; do
        [ -d "$_sw" ] || continue
        _swpid=${_sw##*.}
        case "$_swpid" in ''|*[!0-9]*) continue ;; esac
        [ "$_swpid" = "$$" ] && continue
        [ -d "/proc/$_swpid" ] && continue
        case "$_sw" in
            "$WORK_BASE"/*) [ -n "$(find "$_sw" -maxdepth 0 -mmin +720 2>/dev/null)" ] || continue ;;
        esac
        rm -rf "$_sw" && note "   removed what an interrupted update left: $_sw"
    done
    return 0
}

# Said before the download: a world grown into its memory with no swap is
# where a VPS stops answering during an update. Nothing is refused here;
# vps-install.sh update makes a swap file for such a VPS before it runs this.
UPDATE_LOW_MEM_MB=${M2_UPDATE_LOW_MEM_MB:-512}
note_low_memory() {
    _mi=${M2_UPDATE_MEMINFO:-/proc/meminfo}
    _avail=$(awk '$1 == "MemAvailable:" { print int($2 / 1024); exit }' "$_mi" 2>/dev/null)
    _swap=$(awk '$1 == "SwapTotal:" { print int($2 / 1024); exit }' "$_mi" 2>/dev/null)
    case "$_avail" in ''|*[!0-9]*) return 0 ;; esac
    case "$_swap" in ''|*[!0-9]*) _swap=0 ;; esac
    { [ "$_avail" -lt "$UPDATE_LOW_MEM_MB" ] && [ "$_swap" -eq 0 ]; } || return 0
    note "   little free memory: $_avail MB available and no swap - the machine may answer slowly until the game is stopped for the build; fewer bots or a swap file would spare it (on a VPS, vps-install.sh update makes one)"
    return 0
}

# A start that did not finish (blipu's VPS, 17 October). The folder's VERSION
# comes out of the package, so it says the new version from the moment the
# unpack is done - minutes before the images are built, the migrator has
# prepared the database and the game is up. His VPS was rebooted in those
# minutes (by hand, from a root shell, at 19:16:29 UTC): MariaDB went down in
# the middle of the migrator's seed, the migrator exited 1, the game and the
# panel stayed "Created", and every update after it read "already on 2.2.106
# -- nothing to do" over a world nobody could enter. So the version counts as
# installed only once a start of it has finished: PENDING says "unpacking X"
# while the package goes over the folder, "start X" once all of it is there,
# and is removed only after `compose up' of X returned 0 (an unpack that was
# cut off is unpacked again, never started half-written), and
# an update that finds itself already on the published version looks at what
# the last start left - the migrator exited 0 and the game running - before it
# says there is nothing to do. Anything else is the start finished now, the
# way an update starts it (the images built from cache, the migrator, then the
# game). A game the operator stopped is started too: an update ends with the
# server running, whichever way it began.
PENDING="$ROOT/.m2-update-pending"
service_state() {
    _sid=$( (cd "$COMPOSE_DIR" && compose ps -aq "$1") 2>/dev/null | head -n 1 | tr -d '\r')
    if [ -z "$_sid" ]; then printf 'missing'; return 0; fi
    _sst=$(container inspect --format '{{.State.Status}}:{{.State.ExitCode}}' "$_sid" 2>/dev/null | head -n 1 | tr -d '\r')
    printf '%s' "${_sst:-unknown}"
}
# Prints what is unfinished and returns 0; returns 1 when the last start
# finished. A migrator container that does not exist is no unfinished start
# (an installation that never had one), a game that does not exist is.
pending_is() { [ -f "$PENDING" ] && [ "$(tr -d '\r' < "$PENDING" | head -n 1)" = "$1 $(installed_version)" ]; }
start_unfinished() {
    if pending_is start; then
        printf 'the update to %s was cut off before the server started' "$(installed_version)"
        return 0
    fi
    _um=$(service_state playerbot-migrate)
    case "$_um" in
        exited:0|missing) ;;
        *) printf 'the database preparation (playerbot-migrate) is %s, not exited:0' "$_um"; return 0 ;;
    esac
    _ug=$(service_state game)
    case "$_ug" in
        running:*) ;;
        *) printf 'the game is %s, not running' "$_ug"; return 0 ;;
    esac
    # The images are the version too: the panel bakes the folder's VERSION in
    # at its build, beside client_base/, the client gamedata its "Dane dla
    # klienta gry" builds over. A folder whose VERSION moved while the running
    # panel is an older build (issue #661: a 2.2.140 VPS whose panel compared
    # the world with client 2.0.124, and whose world lacked every item row
    # added since) was "already on 2.2.140 -- nothing to do" for ever. A panel
    # that does not answer, or no version at all, says nothing here.
    _pv=$(running_panel_version)
    case "$_pv" in
        ''|*[!0-9.]*) return 1 ;;
    esac
    [ "$_pv" = "$(installed_version)" ] && return 1
    printf 'the running panel is a build of %s, not of the folder'"'"'s %s - the images were not rebuilt after the unpack' "$_pv" "$(installed_version)"
    return 0
}
running_panel_version() {
    _ppid=$( (cd "$COMPOSE_DIR" && compose ps -q panel) 2>/dev/null | head -n 1 | tr -d '\r')
    [ -n "$_ppid" ] || return 0
    container exec "$_ppid" cat /opt/panel/VERSION 2>/dev/null | head -n 1 | tr -d ' \r\n'
}

run_update() {
    STEP=0
    sweep_stale_work
    rm -rf "$WORK"; mkdir -p "$WORK" || { fail "cannot create $WORK"; return 1; }
    step "reading what is published"
    # What a tool hands over (the header): `run' only, never the panel's watch.
    _given_manifest=""; _given_zip=""
    if [ "$WATCHING" != 1 ]; then
        _given_manifest=${M2_UPDATE_MANIFEST_FILE:-}
        _given_zip=${M2_UPDATE_ZIP:-}
    fi
    if [ -n "$_given_manifest" ]; then
        cp "$_given_manifest" "$WORK/manifest.json" 2>"$WORK/fetch.err" || { fail "the manifest $_given_manifest could not be read: $(head -c 200 "$WORK/fetch.err")"; return 1; }
        note "   the manifest is $_given_manifest (M2_UPDATE_MANIFEST_FILE)"
    else
        fetch_manifest > "$WORK/manifest.json" 2>"$WORK/fetch.err" || { fail "the manifest could not be read: $(head -c 200 "$WORK/fetch.err")"; return 1; }
    fi
    select_package "$WORK/manifest.json"
    if [ -n "$PKG_REFUSAL" ]; then
        # Nothing this folder can take: said, and not a failure - the server
        # keeps running what it runs.
        note "   installed $(installed_version); $PKG_REFUSAL"
        set_status ok "$PKG_REFUSAL"
        rm -rf "$WORK"
        return 0
    fi
    _ver=$(manifest_field "$WORK/manifest.json" version "$PKG_BLOCK")
    _url=$(manifest_field "$WORK/manifest.json" url "$PKG_BLOCK")
    _sha=$(manifest_field "$WORK/manifest.json" sha256 "$PKG_BLOCK" | tr 'A-F' 'a-f')
    [ -n "$_ver" ] && [ -n "$_url" ] && [ -n "$_sha" ] || { fail "the manifest has no $PKG_BLOCK version, url or sha256"; return 1; }
    _what=''
    [ "$PKG_KIND" = protected ] && _what=' (the protected server)'
    note "   installed $(installed_version)$(is_protected && printf ' (protected)'), published $_ver$_what"
    _repair=0
    if [ "$(installed_version)" = "$_ver" ] && pending_is unpacking; then
        note "   the unpacking of $_ver was cut off before it finished - unpacking it again"
    elif [ "$(installed_version)" = "$_ver" ] && [ "$PKG_MIGRATE" != 1 ] && [ "${FORCE:-0}" != 1 ]; then
        # A protected folder whose game data is not whole never built: an
        # update.sh older than the protected line unpacked the package and
        # stopped at the build, and its VERSION says the new version already.
        if is_protected && ! protected_share_complete; then
            note "   already on $_ver, but the protected context lacks its game data (share/) - an older update.sh stopped at the build; finishing it"
            prepare_protected_share || { undo_protected_share; fail "the game data (share/) could not be copied from src/serverfiles/share"; return 1; }
            protected_share_complete || { undo_protected_share; fail "no game data for the protected context: share/ and src/serverfiles/share both lack it - unpack the full protected package over this folder"; return 1; }
            PSHARE_MADE=''
            _repair=1
        elif _unfinished=$(start_unfinished); then
            note "   already on $_ver, but $_unfinished - finishing the start (no download: the images, the database preparation, then the game)"
            _repair=1
        else
            rm -f "$PENDING"
            cp "$WORK/manifest.json" "$ROOT/.m2-vps-update-manifest.json.tmp" && mv "$ROOT/.m2-vps-update-manifest.json.tmp" "$ROOT/.m2-vps-update-manifest.json" || return 1
            note "   already on $_ver -- nothing to do (FORCE=1 to unpack it again)"
            set_status ok "the server is running version $_ver"
            return 0
        fi
    fi
    check_free_space || return 1
    note_low_memory
    if [ "$_repair" != 1 ]; then
        fetch_and_unpack || return 1
        printf 'start %s\n' "$(installed_version)" > "$PENDING" 2>/dev/null || true
    fi
    note "   the folder now says version $(installed_version)"
    migrate_env
    restore_empty_context_dirs
    stage_panel_context || { fail "the panel's build context could not be staged from files/"; return 1; }
    step "building and starting the new version (docker compose up -d --build)"
    # The game goes down first, while MariaDB is still there to take what its
    # db core writes on the way out: `up' recreates a changed service in
    # dependency order, MariaDB before the game, so an update that touched the
    # database's service stopped it under a running game, whose db core then
    # flushed into "Unknown server host 'mariadb'" (two stand-in services, 1
    # October). `stop game' waits for the game's own grace period; the update
    # rebuilds the game anyway, and a failed build leaves it stopped until the
    # next run.
    # By hand the build talks to the terminal; under the panel it goes to the
    # spool's log, which is what the panel's progress page tails.
    if [ "$WATCHING" = 1 ]; then
        compose_build stop >> "$LOG" 2>&1
    else
        compose_build stop
    fi || {
        # compose prints only "didn't complete successfully" for the migrator;
        # its reason is in its own log, which no report carried (Kordyl13's VPS,
        # 2 October), so the tail goes where the report is read.
        if [ "$WATCHING" = 1 ]; then
            ( cd "$COMPOSE_DIR" && echo "[playerbot-migrate]" && compose logs --no-color --tail 80 playerbot-migrate ) >> "$LOG" 2>&1
        else
            ( cd "$COMPOSE_DIR" && echo "[playerbot-migrate]" && compose logs --no-color --tail 80 playerbot-migrate )
        fi
        fail "the new version was not built or not started -- the log says where it stopped"; return 1; }
    rm -f "$PENDING"
    note "the server is now running version $(installed_version)"
    prune_docker_leftovers
    # Keep the exact client/exe requirements for PCs joining this VPS later,
    # after the public manifest has moved to another server release.
    cp "$WORK/manifest.json" "$ROOT/.m2-vps-update-manifest.json.tmp" && mv "$ROOT/.m2-vps-update-manifest.json.tmp" "$ROOT/.m2-vps-update-manifest.json" || return 1
    set_status ok "the server is running version $(installed_version)"
    rm -rf "$WORK"
    return 0
}

kv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

watch() {
    WATCHING=1
    mkdir -p "$SPOOL" 2>/dev/null
    say "watching $SPOOL/request for the panel (server folder $ROOT, $(installed_version))"
    _done=""
    while :; do
        touch "$SPOOL/watcher" 2>/dev/null
        if [ -f "$SPOOL/request" ]; then
            _id=$(kv "$SPOOL/request" id)
            if [ -n "$_id" ] && [ "$_id" != "$_done" ]; then
                _done=$_id
                note "update requested (the panel was told the published version is $(kv "$SPOOL/request" version))"
                run_update || true
            fi
        fi
        sleep "$POLL"
    done
}

# One command, read to its closing brace before any of it runs, and it ends in
# exit: whatever replaces this file while it runs - the unpack above, or
# anybody copying a tree over it - the shell never reads another line of it.
{
# The work folder goes with the script however it ends: a failed download
# left its partial zip behind for good (in RAM, where /tmp is a tmpfs).
trap 'rm -rf "$WORK" "$CHECK_TMP" "$BUILD_OUT" "$BUILD_OUT.rc"' EXIT
trap 'exit 143' INT TERM
case "${1:-run}" in
    run)   check_tree; run_update ;;
    check) check_tree
        # The first line as it always was ("installed X, published Y", read by
        # tools); what this folder would take, when it is not the ordinary
        # package, on a line of its own.
        if fetch_manifest > "$CHECK_TMP"; then
            select_package "$CHECK_TMP"
            if [ -n "$PKG_REFUSAL" ]; then printf 'installed %s; %s\n' "$(installed_version)" "$PKG_REFUSAL"
            else
                printf 'installed %s, published %s\n' "$(installed_version)" "$(manifest_field "$CHECK_TMP" version "$PKG_BLOCK")"
                [ "$PKG_MIGRATE" = 1 ] && printf 'the update switches this folder to the protected server (protectedFrom %s)\n' "$PKG_FROM"
                is_protected && printf 'this folder is the protected server; it takes serverProtected\n'
            fi
        fi
        rm -f "$CHECK_TMP" ;;
    watch) check_tree; watch ;;
    stage) check_tree; stage_panel_context && say "the panel's build context is staged from files/" || die "staging the panel's build context failed" ;;
    env)   check_tree; migrate_env ;;
    # vps-install.sh's first build: the same `up -d --build' and its one
    # retry through archive.ubuntu.com when the default mirror gave nothing.
    build) check_tree; compose_build ;;
    *) printf 'usage: sh %s [run|check|watch|stage|env|build]\n' "$0"; exit 2 ;;
esac
exit $?
}
