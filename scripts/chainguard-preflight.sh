#!/usr/bin/env bash
#
# Pre-flight checks for the "Manual Push Docker Hub Image (Chainguard Fork)"
# workflow (.github/workflows/manual-chainguard.yml).
#
#   scripts/chainguard-preflight.sh <chainguard-tag> <go-version>
#   scripts/chainguard-preflight.sh v1.15.16 1.26.11
#
# That workflow builds NGINX and the controller before it reaches the step that
# installs the Fastly module, so a tag that cannot be built would otherwise only show
# up at the very end of those long builds. This script checks, within seconds and
# before anything is built, the things that are known to end that way. All the
# checks run, so a single run reports every problem it finds.
#
#   1. The Fastly module package (nginx-module-fastly-nxd) for the tag has been
#      published, for amd64 and arm64. Its version is the fork's release version,
#      because the module has to be built against the fork's NGINX.
#   2. The Go version is not older than the one the fork pins (the GOLANG_VERSION
#      file). The workflow overrides the fork's toolchain with its own, and an
#      override older than the fork's would silently downgrade it.
#   3. The golang image that the fork's Makefile compiles in exists for that Go
#      version, for amd64 and arm64. The Makefile chooses the Alpine release, and
#      a new Go release can be available only on newer Alpine releases.
#
# Needs bash, curl and python3, and docker with buildx for the last check. It reads
# public files only, so it needs no credentials. It exits 0 when every check
# passes, 1 when one fails and 2 when it is called wrongly.

set -uo pipefail
# Byte-wise and locale independent, so the output filtering below behaves the same
# everywhere.
export LC_ALL=C

# Where the Fastly module packages are published. Dockerfile.chainguard installs the
# module from here, and check_module fails if it stops doing so.
APK_REPO="https://apk.security.fastly.com/chainguard/rolling/main"
APK_PACKAGE="nginx-module-fastly-nxd"

FORK_RAW="https://raw.githubusercontent.com/chainguard-forks/ingress-nginx"

DOCKERFILE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Dockerfile.chainguard"

# Reads an APKINDEX.tar.gz (argv[1]) and prints the versions of one package (argv[2]),
# one per line. Exits 0 when one of them is the wanted version (argv[3]) or a revision
# of it, such as 1.15.16-r1400 for 1.15.16, and 3 when none is.
LIST_VERSIONS='
import gzip, io, re, sys, tarfile

path, package, wanted = sys.argv[1:4]
with open(path, "rb") as f:
    data = gzip.decompress(f.read())
# The file is a gzip of the signature followed by a gzip of the index itself, so
# this is two tar archives, one after the other.
tar = tarfile.open(fileobj=io.BytesIO(data), ignore_zeros=True)
index = tar.extractfile("APKINDEX").read().decode("utf-8", "replace")
found = False
for block in index.split("\n\n"):
    fields = dict(line.split(":", 1) for line in block.splitlines() if ":" in line)
    if fields.get("P") != package:
        continue
    version = fields.get("V", "")
    print(re.sub(r"[^A-Za-z0-9._~+-]", "?", version))
    if re.fullmatch(re.escape(wanted) + r"([-._].*)?", version):
        found = True
sys.exit(0 if found else 3)
'

failures=0

# Make a value safe to print. Some of what is printed comes from remote files, and
# a line that starts with "::" is a command to GitHub Actions.
clean() {
    printf '%s' "$1" | tr -c '[:alnum:] ._~+/:=-' '?'
}

# fail <title> <message>...: record a problem. The message is all the arguments after
# the title, joined.
fail() {
    local title="$1" msg
    shift
    msg="$(printf '%s' "$@")"
    failures=$((failures + 1))
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error title=${title}::${msg}"
    else
        echo "FAIL: ${msg}" >&2
    fi
}

# warn <title> <message>...: report something that could not be checked.
warn() {
    local title="$1" msg
    shift
    msg="$(printf '%s' "$@")"
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::warning title=${title}::${msg}"
    else
        echo "WARN: ${msg}" >&2
    fi
}

ok() {
    echo "ok: $1"
}

fetch() {
    curl --fail --silent --show-error --location --retry 3 --max-time 30 "$@"
}

# True when version $1 is older than version $2. Both are X.Y.Z.
version_lt() {
    local a1 a2 a3 b1 b2 b3
    IFS=. read -r a1 a2 a3 <<< "$1"
    IFS=. read -r b1 b2 b3 <<< "$2"
    [ "$a1" -lt "$b1" ] && return 0
    [ "$a1" -gt "$b1" ] && return 1
    [ "$a2" -lt "$b2" ] && return 0
    [ "$a2" -gt "$b2" ] && return 1
    [ "$a3" -lt "$b3" ]
}

# 1. The Fastly module for this tag is published, for both architectures.
check_module() {
    local arch index versions list rc
    if ! grep -qF -- "-X ${APK_REPO} \"${APK_PACKAGE}~" "$DOCKERFILE"; then
        fail "Module install line changed" \
            "Dockerfile.chainguard no longer installs ${APK_PACKAGE} from ${APK_REPO}, so this " \
            "check would look in the wrong place. Update scripts/chainguard-preflight.sh to match it."
        return
    fi
    # apk's names for the architectures
    for arch in x86_64 aarch64; do
        index="${TMP}/APKINDEX-${arch}.tar.gz"
        if ! fetch --output "$index" "${APK_REPO}/${arch}/APKINDEX.tar.gz"; then
            fail "Package index unavailable" \
                "Could not download the package index for ${arch} from ${APK_REPO}."
            continue
        fi
        versions="$(python3 -I -c "$LIST_VERSIONS" "$index" "$APK_PACKAGE" "${TAG#v}")"
        rc=$?
        list=""
        if [ -n "$versions" ]; then
            list="$(printf '%s\n' "$versions" | head -n 10 | tr '\n' ' ')"
            list="${list% }"
        fi
        case "$rc" in
            0)
                ok "${APK_PACKAGE} ${TAG#v} is published for ${arch} (published: ${list})"
                ;;
            3)
                fail "Fastly module not published" \
                    "There is no ${APK_PACKAGE} package for ${TAG#v} (${arch}) in ${APK_REPO}; " \
                    "published: ${list:-nothing}. The module has to be built against the fork's " \
                    "NGINX, so it must be published for ${TAG} before this tag can be built."
                ;;
            *)
                fail "Package index unreadable" \
                    "Could not read the package index for ${arch} from ${APK_REPO}."
                ;;
        esac
    done
}

# 2. GO_VERSION is not older than the Go version the fork pins. $1 is the latter.
check_go_version() {
    if version_lt "$GO_VERSION" "$1"; then
        fail "Go older than the fork's" \
            "GO_VERSION is ${GO_VERSION}, but the fork pins Go ${1} for ${TAG}, so the build would " \
            "use an older toolchain than the fork itself does. Raise GO_VERSION in " \
            ".github/workflows/manual-chainguard.yml to ${1} or newer."
    else
        ok "Go ${GO_VERSION} is not older than the Go ${1} that the fork pins for ${TAG}"
    fi
}

# 3. The golang image the fork's Makefile compiles in exists for GO_VERSION, for both
#    architectures. $1 is the fork's Makefile.
check_golang_image() {
    local alpine image out arch
    alpine="$(sed -n 's/.*golang:\$(GO_VERSION)-\(alpine[0-9][0-9.]*\).*/\1/p' "$1" | head -n 1)"
    local alpine_re='^alpine[0-9]+\.[0-9]+$'
    if ! [[ $alpine =~ $alpine_re ]]; then
        warn "Golang image not checked" \
            "Could not find the golang image that the fork's Makefile for ${TAG} compiles in, " \
            "so its existence was not checked."
        return
    fi
    if ! command -v docker > /dev/null; then
        warn "Golang image not checked" \
            "docker is not available, so the existence of golang:${GO_VERSION}-${alpine} was not checked."
        return
    fi
    image="golang:${GO_VERSION}-${alpine}"
    if ! out="$(docker buildx imagetools inspect "$image" 2>&1)"; then
        fail "Golang image not found" \
            "Could not find ${image}, which is what the fork's Makefile for ${TAG} compiles in " \
            "(docker said: $(clean "${out%%$'\n'*}")). A new Go release can be available only on " \
            "newer Alpine releases. Use a Go version that exists for ${alpine}, or a newer fork " \
            "tag, whose Makefile may use a newer Alpine."
        return
    fi
    for arch in amd64 arm64; do
        # The image lists arm64 as linux/arm64/v8
        if ! grep -Eq "^[[:space:]]*Platform:[[:space:]]+linux/${arch}(/v[0-9]+)?[[:space:]]*\$" <<< "$out"; then
            fail "Golang image missing an architecture" \
                "${image} has no linux/${arch} variant, which the build needs."
            return
        fi
    done
    ok "${image}, which the fork's Makefile compiles in, exists for linux/amd64 and linux/arm64"
}

if [ "$#" -ne 2 ]; then
    echo "usage: $0 <chainguard-tag> <go-version>   (for example: $0 v1.15.16 1.26.11)" >&2
    exit 2
fi
TAG="$1"
GO_VERSION="$2"

# The values end up in URLs and image names, so accept nothing but the expected shape.
tag_re='^v[0-9]+\.[0-9]+\.[0-9]+$'
go_re='^[0-9]+\.[0-9]+\.[0-9]+$'
if ! [[ $TAG =~ $tag_re ]]; then
    fail "Invalid Chainguard tag" "The Chainguard tag must look like v1.15.16, not '$(clean "$TAG")'."
    exit 2
fi
if ! [[ $GO_VERSION =~ $go_re ]]; then
    fail "Invalid Go version" "The Go version must look like 1.26.11, not '$(clean "$GO_VERSION")'."
    exit 2
fi
for tool in curl python3; do
    if ! command -v "$tool" > /dev/null; then
        fail "Missing tool" "${tool} is required."
        exit 2
    fi
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Pre-flight checks for Chainguard tag ${TAG}, building with Go ${GO_VERSION}"

check_module

if fork_go="$(fetch "${FORK_RAW}/controller-${TAG}/GOLANG_VERSION")" &&
    fetch --output "${TMP}/Makefile" "${FORK_RAW}/controller-${TAG}/Makefile"; then
    fork_go="$(printf '%s' "$fork_go" | tr -d '[:space:]')"
    if [[ $fork_go =~ $go_re ]]; then
        check_go_version "$fork_go"
    else
        fail "Fork Go version unreadable" \
            "The GOLANG_VERSION file of the fork at ${TAG} does not hold a Go version " \
            "('$(clean "$fork_go")'), so GO_VERSION could not be compared with it."
    fi
    check_golang_image "${TMP}/Makefile"
else
    fail "Fork tag not found" \
        "Could not read GOLANG_VERSION and the Makefile of controller-${TAG} from " \
        "chainguard-forks/ingress-nginx. Does that tag exist?"
fi

if [ "$failures" -ne 0 ]; then
    echo "Pre-flight failed: ${failures} problem(s) found. Nothing was built or published." >&2
    exit 1
fi
echo "Pre-flight passed."
