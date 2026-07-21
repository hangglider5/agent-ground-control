#!/bin/bash

set -euo pipefail
umask 077

usage() {
    echo "Usage: $0 --configuration debug|release --output <directory>" >&2
}

CONFIGURATION=""
OUTPUT_ARGUMENT=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --configuration)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            CONFIGURATION="$2"
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || {
                usage
                exit 64
            }
            OUTPUT_ARGUMENT="$2"
            shift 2
            ;;
        *)
            usage
            exit 64
            ;;
    esac
done

case "$CONFIGURATION" in
    debug | release) ;;
    *)
        usage
        exit 64
        ;;
esac

[ -n "$OUTPUT_ARGUMENT" ] || {
    usage
    exit 64
}

SCRIPT_DIRECTORY="$(cd "$(dirname "$0")" && pwd -P)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"
case "$OUTPUT_ARGUMENT" in
    /*) OUTPUT="$OUTPUT_ARGUMENT" ;;
    *) OUTPUT="$PWD/$OUTPUT_ARGUMENT" ;;
esac
OUTPUT_PARENT="$(dirname "$OUTPUT")"
OUTPUT_NAME="$(basename "$OUTPUT")"
SIGN_IDENTITY="${AGC_SIGN_IDENTITY:--}"

case "$OUTPUT_NAME" in
    "" | "." | ".." | "/")
        echo "Invalid output directory name: $OUTPUT_ARGUMENT" >&2
        exit 64
        ;;
esac

canonicalize_future_directory() {
    local path="$1"
    local suffix=""
    local component
    local parent

    while [ ! -e "$path" ] && [ ! -L "$path" ]; do
        component="$(basename "$path")"
        parent="$(dirname "$path")"
        [ "$parent" != "$path" ] || {
            echo "Could not resolve output parent: $1" >&2
            return 1
        }
        suffix="/$component$suffix"
        path="$parent"
    done
    [ -d "$path" ] || {
        echo "Output ancestor is not a directory: $path" >&2
        return 1
    }
    path="$(cd "$path" && pwd -P)"
    echo "$path$suffix"
}

reject_repository_container() {
    local candidate="${1:-$OUTPUT}"

    case "$REPOSITORY_ROOT" in
        "$candidate" | "$candidate/"*)
            echo "Output must not contain repository root: $candidate" >&2
            exit 65
            ;;
    esac
}

preflight_output() {
    local resolved_output

    if [ -L "$OUTPUT" ]; then
        if [ -d "$OUTPUT" ]; then
            resolved_output="$(cd "$OUTPUT" && pwd -P)"
            reject_repository_container "$resolved_output"
        fi
        echo "Output must not be a symbolic link: $OUTPUT" >&2
        exit 65
    fi
    reject_repository_container
}

OUTPUT_PARENT="$(canonicalize_future_directory "$OUTPUT_PARENT")"
OUTPUT="$OUTPUT_PARENT/$OUTPUT_NAME"
preflight_output

cd "$REPOSITORY_ROOT"

/usr/bin/plutil -lint \
    Packaging/Info.plist \
    Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist \
    Packaging/AgentGroundControl.entitlements >/dev/null

/bin/mkdir -p "$OUTPUT_PARENT"
OUTPUT_PARENT="$(cd "$OUTPUT_PARENT" && pwd -P)"
OUTPUT="$OUTPUT_PARENT/$OUTPUT_NAME"
preflight_output

if [ -L "$OUTPUT" ]; then
    echo "Output must not be a symbolic link: $OUTPUT" >&2
    exit 65
fi
if [ -e "$OUTPUT" ] && [ ! -d "$OUTPUT" ]; then
    echo "Output must be a directory: $OUTPUT" >&2
    exit 65
fi

TRANSACTION_DIRECTORY="$(/usr/bin/mktemp -d "$OUTPUT_PARENT/.${OUTPUT_NAME}.stage.XXXXXX")"
STAGING_DIRECTORY="$TRANSACTION_DIRECTORY/output"
SCRATCH_DIRECTORY="$TRANSACTION_DIRECTORY/swift-build"
ATOMIC_REPLACE_SOURCE="$TRANSACTION_DIRECTORY/atomic-replace.c"
ATOMIC_REPLACE_HELPER="$TRANSACTION_DIRECTORY/atomic-replace"

cleanup_transaction() {
    local phase="${1:-retry}"

    [ -n "${TRANSACTION_DIRECTORY:-}" ] || return 0
    if [ ! -e "$TRANSACTION_DIRECTORY" ] && [ ! -L "$TRANSACTION_DIRECTORY" ]; then
        TRANSACTION_DIRECTORY=""
        return 0
    fi
    /bin/chmod -R u+w "$TRANSACTION_DIRECTORY" 2>/dev/null || true
    if [ "$phase" = "immediate" ] \
        && [ "${AGC_PACKAGE_TEST_FAIL_IMMEDIATE_CLEANUP:-0}" = "1" ]; then
        return 1
    fi
    if /bin/rm -rf "$TRANSACTION_DIRECTORY" \
        && [ ! -e "$TRANSACTION_DIRECTORY" ] \
        && [ ! -L "$TRANSACTION_DIRECTORY" ]; then
        TRANSACTION_DIRECTORY=""
        return 0
    fi
    return 1
}

SIGNAL_EXIT_STATUS=""

cleanup() {
    local status=$?
    local cleanup_failed=0

    trap - EXIT HUP INT TERM
    if ! cleanup_transaction retry; then
        echo "Failed to remove packaging transaction: $TRANSACTION_DIRECTORY" >&2
        cleanup_failed=1
    fi
    if [ -n "$SIGNAL_EXIT_STATUS" ]; then
        status="$SIGNAL_EXIT_STATUS"
    elif [ "$cleanup_failed" -ne 0 ]; then
        status=1
    fi
    exit "$status"
}

on_signal() {
    local status="$1"

    trap - HUP INT TERM
    SIGNAL_EXIT_STATUS="$status"
    if ! cleanup_transaction retry; then
        echo "Warning: retrying packaging cleanup at exit: $TRANSACTION_DIRECTORY" >&2
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

wait_at_signal_checkpoint() {
    local ready_file="${AGC_PACKAGE_TEST_SIGNAL_READY_FILE:-}"

    [ -n "$ready_file" ] || return 0
    : >"$ready_file"
    while [ ! -e "$ready_file.continue" ]; do
        IFS= read -r _ || true
    done
    : >"$ready_file.armed"
    /bin/kill -STOP "$$"
}

wait_at_signal_checkpoint

/bin/cat >"$ATOMIC_REPLACE_SOURCE" <<'AGC_ATOMIC_REPLACE_C'
#define _DARWIN_C_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int fail(const char *message, const char *path) {
    fprintf(stderr, "%s: %s: %s\n", message, path, strerror(errno));
    return 1;
}

int main(int argc, char **argv) {
    struct stat source;
    struct stat destination;
    struct stat destination_parent;
    const char *source_path;
    const char *destination_path;
    const char *destination_parent_path;
    int destination_exists;
    int exit_after_commit;
    unsigned int operation;

    if (argc < 4 || argc > 5) {
        fprintf(
            stderr,
            "usage: atomic-replace <source> <destination> <destination-parent> "
            "[--exit-after-commit]\n"
        );
        return 64;
    }

    source_path = argv[1];
    destination_path = argv[2];
    destination_parent_path = argv[3];
    exit_after_commit = argc == 5 && strcmp(argv[4], "--exit-after-commit") == 0;
    if (argc == 5 && !exit_after_commit) {
        fprintf(stderr, "unknown atomic-replace option: %s\n", argv[4]);
        return 64;
    }

    if (lstat(source_path, &source) != 0) {
        return fail("Could not inspect staged output", source_path);
    }
    if (!S_ISDIR(source.st_mode) || S_ISLNK(source.st_mode)) {
        errno = EINVAL;
        return fail("Staged output is not a real directory", source_path);
    }
    if (stat(destination_parent_path, &destination_parent) != 0) {
        return fail("Could not inspect output parent", destination_parent_path);
    }
    if (source.st_dev != destination_parent.st_dev) {
        errno = EXDEV;
        return fail("Staged output is not on the output filesystem", source_path);
    }

    destination_exists = lstat(destination_path, &destination) == 0;
    if (!destination_exists && errno != ENOENT) {
        return fail("Could not inspect existing output", destination_path);
    }
    if (destination_exists) {
        if (!S_ISDIR(destination.st_mode) || S_ISLNK(destination.st_mode)) {
            errno = EINVAL;
            return fail("Existing output is not a real directory", destination_path);
        }
        if (source.st_dev != destination.st_dev) {
            errno = EXDEV;
            return fail("Existing output is not on the staging filesystem", destination_path);
        }
        operation = RENAME_SWAP;
    } else {
        operation = RENAME_EXCL;
    }

    if (renameatx_np(
            AT_FDCWD,
            source_path,
            AT_FDCWD,
            destination_path,
            operation
        ) != 0) {
        return fail("Atomic output commit failed", destination_path);
    }

    if (exit_after_commit) {
        _exit(86);
    }
    return 0;
}
AGC_ATOMIC_REPLACE_C

/usr/bin/xcrun clang -std=c11 -Wall -Wextra -Werror -O2 \
    "$ATOMIC_REPLACE_SOURCE" -o "$ATOMIC_REPLACE_HELPER"

swift build -c "$CONFIGURATION" --product GroundControlApp \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agentd \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agentctl \
    --scratch-path "$SCRATCH_DIRECTORY"
swift build -c "$CONFIGURATION" --product agent-fixture \
    --scratch-path "$SCRATCH_DIRECTORY"

BIN_DIRECTORY="$(
    swift build -c "$CONFIGURATION" --show-bin-path \
        --scratch-path "$SCRATCH_DIRECTORY"
)"
for PRODUCT in GroundControlApp agentd agentctl agent-fixture; do
    [ -f "$BIN_DIRECTORY/$PRODUCT" ] || {
        echo "Missing required product: $BIN_DIRECTORY/$PRODUCT" >&2
        exit 1
    }
done

APP="$STAGING_DIRECTORY/Agent Ground Control.app"
# The transaction and compiler scratch stay behind the private 0700 transaction
# root. Everything assembled from here is a public distribution artifact.
umask 022
/bin/mkdir -p \
    "$APP/Contents/MacOS" \
    "$APP/Contents/Resources" \
    "$APP/Contents/Library/LaunchAgents" \
    "$STAGING_DIRECTORY/bin"
/bin/chmod 0755 \
    "$STAGING_DIRECTORY" \
    "$STAGING_DIRECTORY/bin" \
    "$APP" \
    "$APP/Contents" \
    "$APP/Contents/MacOS" \
    "$APP/Contents/Resources" \
    "$APP/Contents/Library" \
    "$APP/Contents/Library/LaunchAgents"

/usr/bin/ditto "$BIN_DIRECTORY/GroundControlApp" "$APP/Contents/MacOS/GroundControlApp"
/usr/bin/ditto "$BIN_DIRECTORY/agentd" "$APP/Contents/Resources/agentd"
/usr/bin/ditto "$BIN_DIRECTORY/agentctl" "$APP/Contents/Resources/agentctl"
/usr/bin/ditto "$BIN_DIRECTORY/agent-fixture" "$APP/Contents/Resources/agent-fixture"
/usr/bin/ditto Packaging/Info.plist "$APP/Contents/Info.plist"
/usr/bin/ditto \
    Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist \
    "$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist"

/bin/chmod 0644 \
    "$APP/Contents/Info.plist" \
    "$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist"
/bin/chmod 0755 \
    "$APP/Contents/MacOS/GroundControlApp" \
    "$APP/Contents/Resources/agentd" \
    "$APP/Contents/Resources/agentctl" \
    "$APP/Contents/Resources/agent-fixture"

if [ "$SIGN_IDENTITY" = "-" ]; then
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentd"
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentctl"
    /usr/bin/codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agent-fixture"
    /usr/bin/ditto \
        "$APP/Contents/Resources/agent-fixture" "$APP/Contents/Resources/agent-browser"
    /bin/chmod 0755 "$APP/Contents/Resources/agent-browser"
    /usr/bin/codesign --verify --strict "$APP/Contents/Resources/agent-browser"
    /usr/bin/codesign --force --options runtime --timestamp=none \
        --entitlements Packaging/AgentGroundControl.entitlements --sign "$SIGN_IDENTITY" "$APP"
else
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentd"
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agentctl"
    /usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" \
        "$APP/Contents/Resources/agent-fixture"
    /usr/bin/ditto \
        "$APP/Contents/Resources/agent-fixture" "$APP/Contents/Resources/agent-browser"
    /bin/chmod 0755 "$APP/Contents/Resources/agent-browser"
    /usr/bin/codesign --verify --strict "$APP/Contents/Resources/agent-browser"
    /usr/bin/codesign --force --options runtime \
        --entitlements Packaging/AgentGroundControl.entitlements --sign "$SIGN_IDENTITY" "$APP"
fi

/bin/chmod 0755 "$APP/Contents/_CodeSignature"
/bin/chmod 0644 "$APP/Contents/_CodeSignature/CodeResources"

/usr/bin/ditto "$APP/Contents/Resources/agentctl" "$STAGING_DIRECTORY/bin/agentctl"
/bin/chmod 0755 "$STAGING_DIRECTORY/bin/agentctl"

/usr/bin/plutil -lint \
    "$APP/Contents/Info.plist" \
    "$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist" \
    >/dev/null
/usr/bin/codesign --verify --deep --strict "$APP"
/usr/bin/codesign --verify --strict "$STAGING_DIRECTORY/bin/agentctl"

if [ "${AGC_PACKAGE_TEST_EXIT_AFTER_COMMIT:-0}" = "1" ]; then
    "$ATOMIC_REPLACE_HELPER" \
        "$STAGING_DIRECTORY" "$OUTPUT" "$OUTPUT_PARENT" --exit-after-commit
else
    "$ATOMIC_REPLACE_HELPER" "$STAGING_DIRECTORY" "$OUTPUT" "$OUTPUT_PARENT"
fi

if ! cleanup_transaction immediate; then
    echo "Warning: retrying transaction cleanup at exit: $TRANSACTION_DIRECTORY" >&2
fi
echo "$OUTPUT/Agent Ground Control.app"
echo "$OUTPUT/bin/agentctl"
