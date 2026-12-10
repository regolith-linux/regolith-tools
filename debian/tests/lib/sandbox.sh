# Helpers for the regolith-convert-to-debian autopkgtests.
#
# The tests never run the tool against the testbed itself. Each test builds a
# small root filesystem below a temporary directory, made of copies of the
# testbed's own programs, a hand-written package database that looks like an
# Ubuntu 26.04 Regolith system, and local signed archives. The tool then runs
# inside that root under chroot(8), so whatever it changes stays there.
#
# shellcheck shell=bash

TOOL=/usr/sbin/regolith-convert-to-debian
PREFIX="regolith-convert-to-debian:"
ARCH=$(dpkg --print-architecture)

# Programs the tool, apt and dpkg call.
SANDBOX_PROGRAMS="bash sh awk find sort cmp diff cat rm rmdir mkdir cp mv ln tr sed
grep cut comm md5sum od chmod chown head tail wc env touch readlink dirname basename
mktemp xargs true false printf echo date id ls stat sync uname tee
dpkg dpkg-query dpkg-deb dpkg-split dpkg-divert dpkg-trigger dpkg-maintscript-helper
update-alternatives start-stop-daemon ldconfig tar gzip xz zstd
apt apt-get apt-cache apt-mark apt-config gpgv sqv"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

pass() {
    echo "ok: $*"
}

cleanup_dirs=()
cleanup() {
    local d
    if [ -n "${GNUPGHOME:-}" ] && [ -d "$GNUPGHOME" ]; then
        gpgconf --kill all >/dev/null 2>&1 || true
    fi
    for d in "${cleanup_dirs[@]}"; do
        rm -rf --one-file-system "$d"
    done
}
trap cleanup EXIT

# Copies one path of the testbed into the root at $R, following symbolic links
# so that every link in the chain exists there too.
copy_path() {
    local src=$1 dest target
    dest=$R$src
    if [ -L "$dest" ] || [ -e "$dest" ]; then
        return 0
    fi
    mkdir -p "${dest%/*}"
    if [ -L "$src" ]; then
        target=$(readlink "$src")
        ln -s "$target" "$dest"
        case "$target" in
            /*) copy_path "$target" ;;
            *) copy_path "$(cd "${src%/*}" && pwd -P)/$target" ;;
        esac
    elif [ -d "$src" ]; then
        mkdir -p "$dest"
    elif [ -e "$src" ]; then
        cp -p "$src" "$dest"
    fi
}

# Copies the shared libraries an ELF file needs.
copy_libs() {
    local lib
    for lib in $(ldd "$1" 2>/dev/null | awk '/=> \// { print $3 } /^\t\/[^ ]+ \(/ { print $1 }'); do
        copy_path "$lib"
        copy_path "$(readlink -f "$lib")"
    done
}

is_elf() {
    [ -f "$1" ] && [ "$(head -c 4 "$1" | od -An -c | tr -d ' ')" = '177ELF' ]
}

# Builds the program part of a root at $R: merged-/usr links like the
# testbed, the programs above, apt's and dpkg's private directories, and the
# installed tool.
make_root() {
    R=$(mktemp -d /var/tmp/rctd-root.XXXXXX)
    cleanup_dirs+=("$R")
    chmod 755 "$R"
    local d prog path f
    for d in bin sbin lib lib32 lib64 libx32; do
        if [ -L "/$d" ] && [ -d "/$d" ]; then
            mkdir -p "$R$(readlink -f "/$d")"
            ln -s "$(readlink "/$d")" "$R/$d"
        fi
    done
    mkdir -p "$R/usr/bin" "$R/usr/sbin" "$R/usr/lib" "$R/etc" "$R/tmp" "$R/dev" "$R/var/tmp" "$R/root"
    chmod 1777 "$R/tmp" "$R/var/tmp"
    # The tool is built to run without device nodes; plain files stand in.
    : > "$R/dev/null"
    chmod 666 "$R/dev/null"
    for prog in $SANDBOX_PROGRAMS; do
        path=$(command -v "$prog" 2>/dev/null) || continue
        case "$path" in /*) ;; *) continue ;; esac
        copy_path "$path"
    done
    for d in /usr/lib/apt /usr/lib/dpkg /usr/libexec/dpkg /usr/share/apt /usr/share/dpkg \
        /etc/alternatives /etc/dpkg/dpkg.cfg.d /etc/crypto-policies; do
        [ -d "$d" ] || continue
        find "$d" \( -type f -o -type l \) -print | while IFS= read -r f; do
            copy_path "$f"
        done
    done
    find "$R" -type f -print | while IFS= read -r f; do
        if is_elf "$f"; then
            copy_libs "${f#"$R"}"
        fi
    done
    for f in /etc/passwd /etc/group /etc/nsswitch.conf; do
        [ -f "$f" ] && cp -p "$f" "$R$f"
    done
    install -D -m 0755 "$TOOL" "$R$TOOL"
    mkdir -p "$R/var/lib/dpkg/info" "$R/var/lib/dpkg/updates" "$R/var/lib/dpkg/triggers" \
        "$R/var/lib/dpkg/alternatives" "$R/var/lib/apt/lists/partial" "$R/var/cache/apt/archives/partial" \
        "$R/var/log/apt" "$R/etc/apt/sources.list.d" "$R/etc/apt/preferences.d" \
        "$R/etc/apt/apt.conf.d" "$R/etc/apt/trusted.gpg.d" "$R/etc/dpkg/origins" \
        "$R/usr/share/keyrings" "$R/srv"
    : > "$R/var/lib/dpkg/available"
}

# Runs the tool inside the root with a clean environment and no terminal.
# Sets RC, and leaves its output in $OUT and $ERR.
run_tool() {
    OUT=$(mktemp) ERR=$(mktemp)
    cleanup_dirs+=("$OUT" "$ERR")
    RC=0
    env -i chroot "$R" "$TOOL" "$@" < /dev/null > "$OUT" 2> "$ERR" || RC=$?
}

# Runs a command inside the root.
in_root() {
    env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin chroot "$R" "$@"
}

# Fingerprint of everything the tool promises to leave alone when it declines
# or fails early: /etc (contents, modes, links), the package database and its
# own state directory.
snapshot() {
    (
        cd "$R" || exit 1
        find etc var/lib/dpkg/status var/lib/regolith-convert-to-debian var/backups \
            -printf '%y %m %p -> %l\n' 2>/dev/null | sort
        find etc var/lib/dpkg/status -type f -print0 2>/dev/null | sort -z | xargs -0 md5sum
    )
}

expect_status() {
    local want=$1 what=$2
    if [ "$RC" != "$want" ]; then
        echo "--- stdout" >&2; cat "$OUT" >&2
        echo "--- stderr" >&2; cat "$ERR" >&2
        fail "$what: exit status $RC, expected $want"
    fi
}

# A decline: status 2, one line on stderr with the tool's prefix, matching
# the given extended regular expression, and nothing changed.
expect_decline() {
    local what=$1 pattern=$2 before=$3
    expect_status 2 "$what"
    [ "$(wc -l < "$ERR")" -eq 1 ] || { cat "$ERR" >&2; fail "$what: expected one line on stderr"; }
    grep -q "^$PREFIX" "$ERR" || { cat "$ERR" >&2; fail "$what: stderr lacks the '$PREFIX' prefix"; }
    grep -Eq -- "$pattern" "$ERR" || { cat "$ERR" >&2; fail "$what: stderr does not match /$pattern/"; }
    [ "$(snapshot)" = "$before" ] || fail "$what: the system changed"
    pass "$what"
}

# A fault before any package changed: status 3, the tool's message on the
# last line of stderr, and everything as it was.
expect_fault() {
    local what=$1 pattern=$2 before=$3
    expect_status 3 "$what"
    tail -n 1 "$ERR" | grep -q "^$PREFIX.*$pattern" || { cat "$ERR" >&2; fail "$what: stderr does not end with /$pattern/"; }
    [ "$(snapshot)" = "$before" ] || fail "$what: the system changed"
    [ ! -e "$R/var/lib/regolith-convert-to-debian" ] || fail "$what: left its work directory behind"
    pass "$what"
}

# --- the fake Ubuntu 26.04 system ---------------------------------------------

write_os_release() {
    local id=$1 version=$2 codename=$3
    cat > "$R/etc/os-release" <<EOF
PRETTY_NAME="Test $id $version"
NAME="Test $id"
VERSION_ID="$version"
VERSION_CODENAME=$codename
ID=$id
EOF
}

# One package database stanza on stdin per call, appended to the status file.
add_status() {
    cat >> "$R/var/lib/dpkg/status"
    echo >> "$R/var/lib/dpkg/status"
}

installed_pkg() {
    local name=$1 version=$2 extra=${3:-}
    add_status <<EOF
Package: $name
Status: install ok installed
Priority: optional
Section: misc
Maintainer: Test <test@example.invalid>
Architecture: all
Version: $version
${extra:+$extra
}Description: test package $name
EOF
    : > "$R/var/lib/dpkg/info/$name.list"
    : > "$R/var/lib/dpkg/info/$name.md5sums"
}

# A minimal Ubuntu 26.04 root with Regolith: identity files, sources and an
# empty package database. Archives come from make_archives.
make_ubuntu_system() {
    make_root
    write_os_release ubuntu 26.04 resolute
    echo "Vendor: Ubuntu" > "$R/etc/dpkg/origins/ubuntu"
    echo "Vendor: Debian" > "$R/etc/dpkg/origins/debian"
    ln -s ubuntu "$R/etc/dpkg/origins/default"
    : > "$R/var/lib/dpkg/status"
    : > "$R/usr/share/keyrings/ubuntu-archive-keyring.gpg"
    cat > "$R/etc/apt/sources.list.d/ubuntu.sources" <<'EOF'
Types: deb deb-src
URIs: http://archive.ubuntu.com/ubuntu
Suites: resolute resolute-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
    # The stock sources.list of 26.04 only points at the deb822 file.
    echo "# Ubuntu sources have moved to /etc/apt/sources.list.d/ubuntu.sources" > "$R/etc/apt/sources.list"
}

# --- local signed archives -------------------------------------------------------

new_key() {
    GNUPGHOME=$(mktemp -d /tmp/rctd-gpg.XXXXXX)
    export GNUPGHOME
    cleanup_dirs+=("$GNUPGHOME")
    gpg --batch --quiet --passphrase '' --quick-gen-key "Regolith tools test <test@example.invalid>" ed25519 sign never \
        2>/dev/null || fail "cannot create a test signing key"
}

# build_deb NAME VERSION DIR [extra control lines] [files from a tree]
# Builds NAME_VERSION_all.deb into DIR. FILES_TREE, when set, is copied in.
build_deb() {
    local name=$1 version=$2 dir=$3 extra=${4:-} tree
    tree=$(mktemp -d)
    mkdir -p "$tree/DEBIAN" "$dir"
    if [ -n "${FILES_TREE:-}" ]; then
        cp -a "$FILES_TREE/." "$tree/"
    fi
    cat > "$tree/DEBIAN/control" <<EOF
Package: $name
Version: $version
Architecture: all
Maintainer: Test <test@example.invalid>
Priority: optional
Section: misc
${extra:+$extra
}Description: test package $name
EOF
    if [ -n "${POSTINST:-}" ]; then
        printf '%s\n' "$POSTINST" > "$tree/DEBIAN/postinst"
        chmod 755 "$tree/DEBIAN/postinst"
    fi
    if [ -d "$tree/etc" ]; then
        (cd "$tree" && find etc -type f -printf '/%p\n') > "$tree/DEBIAN/conffiles"
    fi
    dpkg-deb -Zgzip --root-owner-group --build "$tree" "$dir/${name}_${version}_all.deb" >/dev/null ||
        fail "cannot build $name"
    rm -rf "$tree"
}

# finish_archive ROOT SUITE "COMPONENTS" [with-sources]
# Writes indexes for ROOT/pool/<component> and a signed InRelease.
finish_archive() {
    local root=$1 suite=$2 comps=$3 sources=${4:-} comp
    for comp in $comps; do
        mkdir -p "$root/pool/$comp" "$root/dists/$suite/$comp/binary-$ARCH" "$root/dists/$suite/$comp/binary-all"
        (cd "$root" && apt-ftparchive packages "pool/$comp") > "$root/dists/$suite/$comp/binary-$ARCH/Packages" 2>/dev/null
        cp "$root/dists/$suite/$comp/binary-$ARCH/Packages" "$root/dists/$suite/$comp/binary-all/Packages"
        if [ -n "$sources" ]; then
            mkdir -p "$root/dists/$suite/$comp/source"
            : > "$root/dists/$suite/$comp/source/Sources"
        fi
    done
    apt-ftparchive \
        -o "APT::FTPArchive::Release::Origin=Test" \
        -o "APT::FTPArchive::Release::Suite=$suite" \
        -o "APT::FTPArchive::Release::Codename=$suite" \
        -o "APT::FTPArchive::Release::Components=$comps" \
        -o "APT::FTPArchive::Release::Architectures=$ARCH all" \
        release "$root/dists/$suite" > "$root/dists/$suite/Release.tmp" 2>/dev/null
    mv "$root/dists/$suite/Release.tmp" "$root/dists/$suite/Release"
    gpg --batch --yes --quiet --digest-algo SHA512 --clearsign \
        -o "$root/dists/$suite/InRelease" "$root/dists/$suite/Release" || fail "cannot sign $root"
}

# The archives every conversion test uses, inside the root:
#   /srv/debian                    Debian forky (main, contrib, non-free, non-free-firmware)
#   /srv/regolith/debian/unstable  Regolith's Debian archive, suite testing
#   /srv/ppa                       a third-party archive
# and the matching Ubuntu-side package database and sources.
make_archives() {
    local pool tree
    new_key
    mkdir -p "$R/srv/keys"
    gpg --batch --export > "$R/srv/keys/test.gpg"
    cp "$R/srv/keys/test.gpg" "$R/usr/share/keyrings/regolith-archive-keyring.gpg"
    cp "$R/srv/keys/test.gpg" "$R/usr/share/keyrings/example-ppa.gpg"

    # Debian.
    pool=$R/srv/debian/pool/main
    tree=$(mktemp -d)
    mkdir -p "$tree/usr/lib" "$tree/etc/dpkg/origins"
    printf 'PRETTY_NAME="Debian GNU/Linux forky/sid"\nNAME="Debian GNU/Linux"\nVERSION_CODENAME=forky\nID=debian\n' \
        > "$tree/usr/lib/os-release"
    echo "Vendor: Debian" > "$tree/etc/dpkg/origins/debian"
    FILES_TREE=$tree build_deb base-files 14 "$pool"
    rm -rf "$tree"
    build_deb coreutils 9.7-3 "$pool"
    build_deb debian-archive-keyring 2025.1 "$pool"
    build_deb libkeepme1 1.0-1 "$pool"
    build_deb jq 1.8.0-1 "$pool"
    finish_archive "$R/srv/debian" forky "main contrib non-free non-free-firmware" with-sources

    # Regolith's Debian archive.
    pool=$R/srv/regolith/debian/unstable/pool/main
    build_deb regolith-desktop 3.5.1-1 "$pool" "Depends: regolith-session-common"
    if [ -n "${FAIL_ONCE:-}" ]; then
        # shellcheck disable=SC2016 # the script runs later, inside the root
        POSTINST='#!/bin/sh
if [ "$1" = configure ] && [ -e /etc/regolith-fail-once ]; then rm -f /etc/regolith-fail-once; exit 1; fi
exit 0' build_deb regolith-session-common 1.3.1-1 "$pool"
    else
        build_deb regolith-session-common 1.3.1-1 "$pool"
    fi
    build_deb regolith-ubuntu-schemas 1.0-1 "$pool" "Depends: ubuntu-settings-schemas"
    finish_archive "$R/srv/regolith/debian/unstable" testing main

    # A third-party archive that is configured on the Ubuntu side.
    pool=$R/srv/ppa/pool/main
    build_deb ppa-tool 2.0~ppa1 "$pool"
    build_deb jq 1.9~ppa1 "$pool"
    finish_archive "$R/srv/ppa" resolute main

    cat > "$R/etc/apt/sources.list.d/regolith.list" <<'EOF'
deb [arch=amd64,arm64 signed-by=/usr/share/keyrings/regolith-archive-keyring.gpg] file:/srv/regolith/ubuntu/unstable resolute main
EOF
    cat > "$R/etc/apt/sources.list.d/ppa.sources" <<'EOF'
Types: deb
URIs: file:/srv/ppa
Suites: resolute
Components: main
Signed-By: /usr/share/keyrings/example-ppa.gpg
EOF
    cat > "$R/etc/apt/sources.list.d/example.list" <<'EOF'
# A vendor repository.
deb [signed-by=/usr/share/keyrings/example-ppa.gpg] https://example.invalid/apt stable main
EOF
    # The Ubuntu side keeps its package lists up to date; only the PPA is
    # reachable here, so refresh just that one.
    mkdir -p "$R/var/tmp/ppa-only"
    cp "$R/etc/apt/sources.list.d/ppa.sources" "$R/var/tmp/ppa-only/"
    in_root apt-get -q -o Dir::Etc::sourcelist=/dev/null -o Dir::Etc::sourceparts=/var/tmp/ppa-only update \
        >/dev/null 2>&1 || fail "cannot read the test PPA"
    rm -rf "$R/var/tmp/ppa-only"

    # What is installed on the Ubuntu side.
    installed_pkg base-files 14ubuntu5
    installed_pkg gnu-coreutils 9.7-3ubuntu1
    installed_pkg ubuntu-keyring 2025.02.18
    installed_pkg debian-archive-keyring 2025.1
    installed_pkg regolith-desktop 3.5.0-1ubuntu1 "Depends: regolith-session-common"
    installed_pkg regolith-session-common 1.3.0-1ubuntu1
    installed_pkg regolith-ubuntu-schemas 1.0-1ubuntu1
    installed_pkg ppa-tool 2.0~ppa1
    installed_pkg jq 1.8.0-1ubuntu1
    installed_pkg libkeepme1 1.0-1ubuntu1
    printf 'edited by the admin\n' > "$R/etc/ubuntu-tool.conf"
    printf 'as shipped\n' > "$R/etc/ubuntu-pristine.conf"
    installed_pkg ubuntu-tool 1.0 "Depends: libkeepme1
Conffiles:
 /etc/ubuntu-tool.conf $(printf 'as shipped\n' | md5sum | cut -d' ' -f1)
 /etc/ubuntu-pristine.conf $(printf 'as shipped\n' | md5sum | cut -d' ' -f1)"
    printf 'Package: libkeepme1\nArchitecture: all\nAuto-Installed: 1\n' > "$R/var/lib/apt/extended_states"
}

# The options that point the tool at the local archives.
# shellcheck disable=SC2034 # used by the test scripts that source this file
LOCAL_MIRRORS=(--debian-mirror file:/srv/debian --debian-keyring /srv/keys/test.gpg --regolith-mirror file:/srv/regolith)

# The report lines the fake system must produce, sorted.
expected_report() {
    sort <<'EOF'
disable source: /etc/apt/sources.list.d/example.list
disable source: /etc/apt/sources.list.d/ppa.sources
disable source: /etc/apt/sources.list.d/ubuntu.sources
keep: ppa-tool
kept modified conffile: /etc/ubuntu-tool.conf
remove: regolith-ubuntu-schemas
remove: ubuntu-keyring
remove: ubuntu-tool
replace: gnu-coreutils -> coreutils
EOF
}

expect_report() {
    local what=$1
    if ! diff -u <(expected_report) <(sort "$OUT"); then
        fail "$what: unexpected report on standard output"
    fi
}
