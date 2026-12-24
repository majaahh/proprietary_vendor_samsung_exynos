#!/bin/bash
# shellcheck disable=SC1090,SC2115,SC2317
# SPDX-FileCopyrightText: Maja Błaszczak
# SPDX-License-Identifier: Apache-2.0

# [
_PRINT_USAGE()
{
    echo "Usage: ./check.sh <MODEL/CSC> [arguments]"
    echo "Arguments:"
    echo "--check-only    Checks if current contains latest/forced firmwares only"
    echo "-f,--force      Forces dirs overwrite"
    echo "-u,--upload     Commits and uploads to GitHub"
    echo "--firmware      Forces specific firmware"
}

WRITE_BLOB_ENTRIES()
{
    local SRC_PREFIX="$1"
    local DST_PREFIX="$2"
    local MODE="$3"
    shift 3

    local i SRC_PATH DST_PATH SHA
    for i in "$@"; do
        SRC_PATH="$SRC_PREFIX/$i"
        DST_PATH="$DST_PREFIX/$i"
        SHA=""

        if [[ "$MODE" == "pinned" ]] && [[ -f "$FW_OUT_DIR/$SRC_PATH" ]]; then
            SHA="$(sha1sum -- "$FW_OUT_DIR/$SRC_PATH")" || return 1
            SHA="|${SHA%% *}"
        fi

        if [[ "$MODE" == "relocated" ]]; then
            echo "$SRC_PATH:$DST_PATH" || return 1
        else
            echo "$DST_PATH$SHA" || return 1
        fi
    done
}

APPEND_CURRENT_FIRMWARE()
{
    local FILE="$1"
    local ENTRY="$2"
    local ENTRIES=()
    local SORT_KEYS=()
    local VERSION
    local SORTED
    local TMP_FILE

    mkdir -p "${FILE%/*}" || return 1
    if [ ! -f "$FILE" ]; then
        echo "$ENTRY" > "$FILE"
        return
    fi

    mapfile -t ENTRIES < "$FILE" || return 1
    for i in "$ENTRY" "${ENTRIES[@]}"; do
        VERSION="${i##*/}"
        if [ "${#VERSION}" -gt "5" ]; then
            VERSION="${VERSION: -5}"
        fi
        SORT_KEYS+=("$VERSION $i")
    done

    SORTED="$(sort -r -u < <(printf '%s\n' "${SORT_KEYS[@]}"))" || return 1

    TMP_FILE="$(mktemp)" || return 1
    if ! cut -d " " -f 2- <<< "$SORTED" > "$TMP_FILE" || \
            ! chmod --reference="$FILE" "$TMP_FILE" || \
            ! mv -f "$TMP_FILE" "$FILE"; then
        rm -f "$TMP_FILE"
        return 1
    fi

    return 0
}

GET_RELEASE_STATE()
{
    local STATE
    if STATE="$(gh release view "$TAG" "${REPO_ARGS[@]}" --json isDraft --jq '.isDraft' 2>&1)"; then
        echo "$STATE"
    elif [[ "$STATE" == "release not found" ]]; then
        echo "missing"
    else
        echo "$STATE" >&2
        return 1
    fi
}

# https://github.com/salvogiangri/UN1CA/blob/3.2.1/scripts/utils/common_utils.sh#L561
READ_BYTES_AT()
{
    local FILE="$1"
    local OFFSET="$2"
    local BYTES="$3"
    if [ ! -f "$FILE" ]; then
        echo "File not found: $FILE" >&2
        return 1
    fi

    local FILE_SIZE
    FILE_SIZE="$(wc -c "$FILE" | cut -d " " -f 1)" || return 1
    if ! [[ "$OFFSET" =~ ^[0-9]+$ ]] || [[ "$OFFSET" -gt "$FILE_SIZE" ]]; then
        echo "Offset value not valid: $OFFSET" >&2
        return 1
    fi
    if ! [[ "$BYTES" =~ ^[0-9]+$ ]] || [[ "$BYTES" -gt "$((FILE_SIZE - OFFSET))" ]]; then
        echo "Bytes value not valid: $BYTES" >&2
        return 1
    fi

    local READ
    local LENGTH
    READ="$(xxd -p -l "$BYTES" --skip "$OFFSET" "$FILE")" || return 1
    LENGTH="${#READ}"

    while [[ "$LENGTH" -gt 0 ]]; do
        echo -n "${READ:$LENGTH-2:2}"
        LENGTH="$((LENGTH - 2))"
    done
    echo ""
}

EXTRACT_IMAGE()
{
    local PARTITION="$1"
    local DEST="$2"
    local MAGIC DIR

    DIR="$(dirname "$DEST")"

    for f in "$AP_TAR" "$CSC_TAR"; do
        for j in "$PARTITION.img" "$PARTITION.img.ext4" "$PARTITION.img.lz4"; do
            if ! tar tf "$f" "$j" &> /dev/null; then
                continue
            fi

            echo "Extracting $j from $(basename "$f")"
            rm -f "$DEST" || return 1
            tar xf "$f" -C "$DIR" "$j" || return 1
            if [[ "$j" == *.lz4 ]]; then
                echo "Decompressing $j"
                lz4 -d --rm "$DIR/$j" "$DEST" || return 1
            elif [[ "$DIR/$j" != "$DEST" ]]; then
                mv -f "$DIR/$j" "$DEST" || return 1
            fi

            # https://android.googlesource.com/platform/system/core/+/refs/tags/android-15.0.0_r1/libsparse/sparse_format.h#39
            MAGIC="$(READ_BYTES_AT "$DEST" "0" "4")" || return 1
            if [[ "$MAGIC" == "ed26ff3a" ]]; then
                echo "Unsparsing $(basename "$DEST")"
                simg2img "$DEST" "$DIR/unsparse_$PARTITION.img" || return 1
                mv -f "$DIR/unsparse_$PARTITION.img" "$DEST" || return 1
            fi
            return 0
        done
    done

    echo "Missing $PARTITION image in AP and CSC archives" >&2
    return 1
}

PUSH_FIRMWARE_UPDATE()
{
    local REMOTE_HEAD REMOTE_TAG LAST_HEAD="" LAST_TAG="" TAG_COMMIT
    local i
    local -a REFS

    for i in {1..5}; do
        git fetch --no-tags origin "refs/heads/$BRANCH" || return 1
        REMOTE_HEAD="$(git rev-parse FETCH_HEAD)" || return 1
        REMOTE_TAG="$(git ls-remote --refs origin "refs/tags/$TAG")" || return 1
        if [[ "$REMOTE_HEAD" == "$LAST_HEAD" ]] && [[ "$REMOTE_TAG" == "$LAST_TAG" ]]; then
            return 1
        fi

        if ! git merge-base --is-ancestor "$REMOTE_HEAD" HEAD; then
            if ! git rebase --no-autostash "${REBASE_ARGS[@]}" "$REMOTE_HEAD"; then
                git rebase --abort
                return 1
            fi
        fi

        REFS=("HEAD:refs/heads/$BRANCH")
        if [[ -z "$REMOTE_TAG" ]]; then
            TAG_COMMIT="$(git log -1 --format=%H -S"$FIRMWARE" -- "$CURRENT_FILE")" || return 1
            if [[ -z "$TAG_COMMIT" ]]; then
                echo "Cannot find the commit that records $FIRMWARE" >&2
                return 1
            fi
            REFS+=("$TAG_COMMIT:refs/tags/$TAG")
        fi

        if git push --atomic origin "${REFS[@]}"; then
            return 0
        fi
        LAST_HEAD="$REMOTE_HEAD"
        LAST_TAG="$REMOTE_TAG"
    done

    echo "Could not publish $TAG after five push attempts" >&2
    return 1
}

STRING="$1"
UPDATE=true
AP_TAR=""
BL_TAR=""
CSC_TAR=""
BOARD=""
BL_LOCK=""
OUT_FILES=()
OUT_FILES_COMPRESSED=()
PROPRIETARY_FILES_FILE=""
FILE_CONTEXT_FILE=""
FS_CONFIG_FILE=""
BRANCH=""
TAG=""
TEEGRIS_BLOBS=()
SKIP_DOWNLOAD=false
FORCE=false
UPLOAD=false
FIRMWARE=""
CHECK_ONLY=false
SRC_DIR="$(pwd)"
OUT_DIR="$SRC_DIR/out"
# ]

if [[ -z "$STRING" ]]; then
    _PRINT_USAGE
    exit 1
fi

# https://github.com/salvogiangri/UN1CA/blob/3.0.0/scripts/utils/firmware_utils.sh#L136-L149
MODEL="$(cut -d "/" -f 1 -s <<< "$STRING")"
if [[ -z "$MODEL" ]]; then
    _PRINT_USAGE
    exit 1
fi

CSC="$(cut -d "/" -f 2 -s <<< "$STRING")"
if [[ -z "$CSC" ]]; then
    _PRINT_USAGE
    exit 1
elif [[ "${#CSC}" != "3" ]]; then
    exit 1
fi

shift
while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == "--check-only" ]]; then
        CHECK_ONLY=true
    elif [[ "$1" == "-f" ]] || [[ "$1" == "--force" ]]; then
        FORCE=true
    elif [[ "$1" == "--firmware" ]]; then
        if [[ -z "$2" ]] || [[ "$2" == "-"* ]]; then
            echo "Missing argument for $1" >&2
            exit 1
        fi
        FIRMWARE="$2"
        shift
    elif [[ "$1" == "-u" ]] || [[ "$1" == "--upload" ]]; then
        UPLOAD=true
    else
        echo "Unknown argument: $1"
        _PRINT_USAGE
        exit 1
    fi

    shift
done

if [[ -z "$FIRMWARE" ]]; then
    FIRMWARE="$(asgard-rs checkupdate "$MODEL" "$CSC")" || exit 1
fi

if [[ ! "$FIRMWARE" =~ ^[[:alnum:]]+/[[:alnum:]]+(/[[:alnum:]]*){0,2}$ ]]; then
    echo "Invalid firmware: $FIRMWARE" >&2
    exit 1
fi

LATEST_SHORTVERSION="$(echo "$FIRMWARE" | cut -d'/' -f1)"
LATEST_CSCVERSION="$(echo "$FIRMWARE" | cut -d'/' -f2)"
TMP_DIR="$OUT_DIR/tmp-$LATEST_SHORTVERSION"
FW_DIR="$OUT_DIR/fw-$LATEST_SHORTVERSION"
FW_OUT_DIR="$OUT_DIR/fw_out-$LATEST_SHORTVERSION"
OMC="$(echo "$FIRMWARE" \
        | cut -d/ -f2 \
        | sed "s/^$(echo "$MODEL" | sed -E 's/^SM-//; s/-//g')//" \
        | cut -c1-3)"

CURRENT_FILE="$SRC_DIR/current/${MODEL}_${CSC}_${OMC}"
TAG="${LATEST_SHORTVERSION}_${CSC}_${OMC}"
REPO_ARGS=()
if [[ -n "${REPO:-${GITHUB_REPOSITORY:-}}" ]]; then
    REPO_ARGS=(--repo "${REPO:-$GITHUB_REPOSITORY}")
fi

if [[ -f "$CURRENT_FILE" ]] && grep -Fxq "$FIRMWARE" "$CURRENT_FILE"; then
    UPDATE=false
    if $UPLOAD || { $CHECK_ONLY && [[ -n "$GITHUB_ACTIONS" ]]; }; then
        RELEASE_STATE="$(GET_RELEASE_STATE)" || exit 1
        if [[ "$RELEASE_STATE" != "false" ]]; then
            UPDATE=true
        fi
    fi
fi

if $CHECK_ONLY || ! $UPDATE; then
    if [[ -n "$GITHUB_ACTIONS" ]] && $UPDATE; then
        echo "update=1" >> "$GITHUB_ENV" || exit 1
    fi
    exit 0
fi

if ! $FORCE && [[ -d "$FW_OUT_DIR" ]]; then
    echo "Firmware out dir exists, use --force to reuse it"
    exit 1
fi

if [[ -d "$FW_DIR" ]]; then
    if [[ "$(find "$FW_DIR" -name "BL*")" ]] && \
        [[ "$(find "$FW_DIR" -name "AP*")" ]] && \
        [[ "$(find "$FW_DIR" -name "CSC*")" ]] && \
        [[ "$(find "$FW_DIR" -name "HOME_CSC*")" ]]; then
        echo "Latest firmware is already extracted, skipping download."
        SKIP_DOWNLOAD=true
    fi
fi

if ! $SKIP_DOWNLOAD; then
    ZIP_FILE="$TMP_DIR/${LATEST_SHORTVERSION}_${LATEST_CSCVERSION}.zip"
    mkdir -p "$TMP_DIR" || exit 1
    for i in {1..10}; do
        if asgard-rs download "$MODEL" "$CSC" --firmware "$FIRMWARE" -o "$ZIP_FILE.enc4" --decrypt --resume; then
            break
        fi

        if [[ "$i" == 10 ]]; then
            exit 1
        fi

        sleep 5
    done

    if [[ ! -f "$ZIP_FILE" ]]; then
        echo "Downloaded firmware ZIP not found" >&2
        exit 1
    fi
    rm -rf "$FW_DIR" || exit 1
    mkdir -p "$FW_DIR" || exit 1
    unzip "$ZIP_FILE" -d "$FW_DIR" && rm -rf "$TMP_DIR" || exit 1
fi

AP_TAR="$(find "$FW_DIR" -name "AP*")"
BL_TAR="$(find "$FW_DIR" -name "BL*")"
CSC_TAR="$(find "$FW_DIR" -name "CSC*")"
AP_LIST="$(tar -tf "$AP_TAR")" || exit 1

if [[ ! -d "$FW_OUT_DIR" ]]; then
    mkdir -p "$FW_OUT_DIR" || exit 1
fi

if [[ -z "$(find "$FW_OUT_DIR" -maxdepth 1 -type f -name "*.pit" -print -quit)" ]]; then
    echo "Extracting PIT"
    tar --wildcards --exclude="*/*" -C "$FW_OUT_DIR" -xf "$CSC_TAR" "*.pit" || exit 1
fi

if [[ ! -f "$FW_OUT_DIR/${LATEST_SHORTVERSION}_patched_vbmeta.tar" ]]; then
    if tar -tf "$AP_TAR" | grep -qx "vbmeta.img.lz4"; then
        echo "Extracting vbmeta image"
        mkdir -p "$TMP_DIR"
        tar -C "$TMP_DIR" -xf "$AP_TAR" "vbmeta.img.lz4" || exit 1

        echo "Decompressing vbmeta image"
        lz4 -q -f -d "$TMP_DIR/vbmeta.img.lz4" "$TMP_DIR/vbmeta.img" && rm -f "$TMP_DIR/vbmeta.img.lz4" || exit 1

        echo "Patching vbmeta image"
        printf '\x03' | dd of="$TMP_DIR/vbmeta.img" bs=1 seek=123 count=1 conv=notrunc &> /dev/null || exit 1

        echo "Compressing vbmeta image"
        lz4 -B6 --content-size -q --rm "$TMP_DIR/vbmeta.img" "$TMP_DIR/vbmeta.img.lz4"  &> /dev/null || exit 1

        echo "Packing vbmeta image"
        ( cd "$TMP_DIR" && tar -cf "$FW_OUT_DIR/${LATEST_SHORTVERSION}_patched_vbmeta.tar" "vbmeta.img.lz4" && rm -f "vbmeta.img.lz4" ) || exit 1

        rm -rf "$TMP_DIR" || exit 1
    fi
fi

HAS_SUPER=false
if grep -Fxq "super.img.lz4" <<< "$AP_LIST"; then
    HAS_SUPER=true
    if [[ ! -f "$FW_OUT_DIR/super.img" ]]; then
        EXTRACT_IMAGE super "$FW_OUT_DIR/super.img" || exit 1
    fi
fi

for i in "product" "vendor"; do
    if [[ -d "$FW_OUT_DIR/$i" ]]; then
        continue
    fi

    if [[ -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR" || exit 1
    fi
    mkdir -p "$TMP_DIR"

    mkdir -p "$FW_OUT_DIR/$i" "$TMP_DIR/mount" || exit 1

    if $HAS_SUPER; then
        if ! "$SRC_DIR/tools/lpunpack" -p "$i" "$FW_OUT_DIR/super.img" "$TMP_DIR"; then
            "$SRC_DIR/tools/lpunpack" -p "${i}_a" "$FW_OUT_DIR/super.img" "$TMP_DIR" || {
                rm -rf "$FW_OUT_DIR/$i"
                exit 1
            }
            mv "$TMP_DIR/${i}_a.img" "$TMP_DIR/$i.img" || {
                rm -rf "$FW_OUT_DIR/$i"
                exit 1
            }
        fi
    else
        EXTRACT_IMAGE "$i" "$TMP_DIR/$i.img" || {
            rm -rf "$FW_OUT_DIR/$i"
            exit 1
        }
    fi

    sudo mount "$TMP_DIR/$i.img" "$TMP_DIR/mount" || exit 1
    sudo cp -a -T "$TMP_DIR/mount" "$FW_OUT_DIR/$i" || exit 1

    sudo chown -hR "$(whoami):$(whoami)" "$FW_OUT_DIR/$i" || exit 1
    sudo umount "$TMP_DIR/mount" && rm -rf "$TMP_DIR/mount" || exit 1

    if [[ "$i" == "product" ]]; then
        PROP="product/etc/build.prop"
    else
        PROP="$i/build.prop"
    fi

    cp -a "$FW_OUT_DIR/$PROP" "$FW_OUT_DIR/${LATEST_SHORTVERSION}_$i.prop"

    echo "Compressing $i image"
    ( cd "$TMP_DIR" && 7z a -tzip -mx=0 -mmt="$(nproc --all)" -snl "$FW_OUT_DIR/${LATEST_SHORTVERSION}_$i.zip" "$i.img" ) || exit 1
    rm -f "$TMP_DIR/$i.img"

    echo "Compressing extracted $i"
    ( cd "$FW_OUT_DIR" && 7z a -tzip -mx=0 -mmt="$(nproc --all)" -snl "$FW_OUT_DIR/${LATEST_SHORTVERSION}_$i-extracted.zip" "$i" ) || exit 1

    if [[ "$i" == "vendor" ]]; then
        grep -r "ro.product.board" "$FW_OUT_DIR/vendor/build.prop" | cut -d'=' -f2 > "$FW_OUT_DIR/board.txt"
        grep -r "ro.vendor.build.security_patch" "$FW_OUT_DIR/vendor/build.prop" | cut -d'=' -f2 > "$FW_OUT_DIR/spl.txt"
        echo "Compressing firmware and TEEgris firmware"
        ( cd "$FW_OUT_DIR/vendor" && 7z a -tzip -mx=0 -mmt="$(nproc --all)" -snl "$FW_OUT_DIR/${LATEST_SHORTVERSION}_firmware_tee.zip" "firmware" "tee" ) || exit 1
    elif [[ "$i" == "product" ]]; then
        grep -r "ro.product.build.version.release" "$FW_OUT_DIR/product/etc/build.prop" | cut -d'=' -f2 | head -n 1 > "$FW_OUT_DIR/android.txt"
    fi

    while IFS= read -r i; do
        if [[ "$(stat -c%s "$i")" -ge "2147483647" ]]; then
            rm -f "$i"
        fi
    done < <(find "$FW_OUT_DIR" -maxdepth 1 -type f -name "${LATEST_SHORTVERSION}_$i-extracted*.zip")

    rm -rf "$TMP_DIR" || exit 1
done

BOARD="$(tr -d '\r' < "$FW_OUT_DIR/board.txt")" || exit 1
BL_LIST="$(tar -tf "$BL_TAR")" || exit 1

if [[ ! -f "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel.tar" ]] || [[ ! -f "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel_compressed.tar" ]]; then
    FILES=("boot.img" "dtbo.img" "init_boot.img" "vendor_boot.img" "recovery.img")

    if [[ ! -d "$TMP_DIR" ]]; then
        mkdir -p "$TMP_DIR" || exit 1
    fi

    for i in "${FILES[@]}"; do
        LZ4="$i.lz4"
        SRC=""

        if grep -qx "$LZ4" <<< "$BL_LIST"; then
            SRC="$BL_TAR"
        elif grep -qx "$LZ4" <<< "$AP_LIST"; then
            SRC="$AP_TAR"
        else
            continue
        fi

        echo "Extracting $i from $(basename "$SRC")"
        tar -C "$TMP_DIR" -xf "$SRC" "$LZ4" || exit 1

        echo "Decompressing $i"
        lz4 -q -f -d "$TMP_DIR/$LZ4" "$TMP_DIR/$i" || exit 1
        OUT_FILES+=("$i")
        OUT_FILES_COMPRESSED+=("$LZ4")
    done

    if [[ -d "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel.tar" ]]; then
        rm -f "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel.tar" || exit 1
    fi

    if [[ -d "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel_compressed.tar" ]]; then
        rm -f "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel_compressed.tar" || exit 1
    fi

    echo "Creating kernel tar"
    ( cd "$TMP_DIR" && tar cf "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel.tar" "${OUT_FILES[@]}" && rm -f "${OUT_FILES[@]}" || exit 1 ) || exit 1

    echo "Creating kernel tar with compressed images"
    ( cd "$TMP_DIR" && tar cf "$FW_OUT_DIR/${LATEST_SHORTVERSION}_kernel_compressed.tar" "${OUT_FILES_COMPRESSED[@]}" && rm -f "${OUT_FILES_COMPRESSED[@]}" || exit 1 ) || exit 1

    rm -rf "$TMP_DIR" || exit 1
fi

if grep -Fxq "sboot.bin.lz4" <<< "$BL_LIST"; then
    BOOT_ARGS="$(
        set -o pipefail
        tar -xOf "$BL_TAR" "sboot.bin.lz4" | lz4 -dc | strings -a | sed -n '/androidboot\./p'
    )" || exit 1

    if grep -Fq "androidboot.warranty_bit=" <<< "$BOOT_ARGS"; then
        echo "Checking bootloader lock status"
        BL_LOCK=false
        if grep -Fq "androidboot.other" <<< "$BOOT_ARGS"; then
            BL_LOCK=true
        fi
    fi
fi

if $UPLOAD; then
    BRANCH="$(git symbolic-ref --quiet --short HEAD)" || {
        echo "Detached HEAD; cannot determine current branch" >&2
        exit 1
    }
    git fetch --no-tags origin "refs/heads/$BRANCH" || exit 1
    git merge --ff-only FETCH_HEAD || exit 1
fi

PROPRIETARY_FILES_FILE="$SRC_DIR/proprietary-files/$MODEL/$LATEST_SHORTVERSION"
FILE_CONTEXT_FILE="$SRC_DIR/file_context/$MODEL/$LATEST_SHORTVERSION"
FS_CONFIG_FILE="$SRC_DIR/fs_config/$MODEL/$LATEST_SHORTVERSION"

mkdir -p "${PROPRIETARY_FILES_FILE%/*}" "${FILE_CONTEXT_FILE%/*}" "${FS_CONFIG_FILE%/*}" || exit 1
if [[ -f "$SRC_DIR/configs/$BOARD.sh" ]]; then
    source "$SRC_DIR/configs/$BOARD.sh" || exit 1
fi

if [[ -d "$FW_OUT_DIR/vendor/tee" ]]; then
    TEEGRIS_FILES="$(find "$FW_OUT_DIR/vendor/tee" -type f -printf '%P\n')" || exit 1
    if [[ -n "$TEEGRIS_FILES" ]]; then
        mapfile -t TEEGRIS_BLOBS < <(sort <<< "$TEEGRIS_FILES")
    fi
fi

echo "Generating basic proprietary-files list"
{
    if [[ ${#AUDIO_BLOBS[@]} -gt 0 ]]; then
        echo "# Audio - Firmware"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware" "" "${AUDIO_BLOBS[@]}" || exit 1
        echo ""
    fi
    if [[ ${#FIRMWARE_BLOBS[@]} -gt 0 ]]; then
        echo "# Firmware"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware" "" "${FIRMWARE_BLOBS[@]}" || exit 1
        echo ""
    fi
    echo "# Security - TEEgris - Firmware"
    WRITE_BLOB_ENTRIES "vendor/tee" "vendor/tee" "" "${TEEGRIS_BLOBS[@]}" || exit 1

    echo ""
    echo "# Pinned"
    if [[ ${#AUDIO_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Audio - Firmware - from $MODEL - $LATEST_SHORTVERSION"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware" pinned "${AUDIO_BLOBS[@]}" || exit 1
    fi
    if [[ ${#FIRMWARE_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Firmware - from $MODEL - $LATEST_SHORTVERSION"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware" pinned "${FIRMWARE_BLOBS[@]}" || exit 1
    fi
    echo ""
    echo "# Security - TEEgris - Firmware - from $MODEL - $LATEST_SHORTVERSION"
    WRITE_BLOB_ENTRIES "vendor/tee" "vendor/tee" pinned "${TEEGRIS_BLOBS[@]}" || exit 1

    echo ""
    echo "# Pinned with path to model"
    if [[ ${#AUDIO_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Audio - Firmware - from $MODEL - $LATEST_SHORTVERSION"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware/$MODEL" pinned "${AUDIO_BLOBS[@]}" || exit 1
    fi
    if [[ ${#FIRMWARE_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Firmware - from $MODEL - $LATEST_SHORTVERSION"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware/$MODEL" pinned "${FIRMWARE_BLOBS[@]}" || exit 1
    fi
    echo ""
    echo "# Security - TEEgris - Firmware - from $MODEL - $LATEST_SHORTVERSION"
    WRITE_BLOB_ENTRIES "vendor/tee" "vendor/firmware/tee/$MODEL" pinned "${TEEGRIS_BLOBS[@]}" || exit 1

    echo ""
    echo "# With path to model"
    if [[ ${#AUDIO_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Audio - Firmware"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware/$MODEL" relocated "${AUDIO_BLOBS[@]}" || exit 1
    fi
    if [[ ${#FIRMWARE_BLOBS[@]} -gt 0 ]]; then
        echo ""
        echo "# Firmware"
        WRITE_BLOB_ENTRIES "vendor/firmware" "vendor/firmware/$MODEL" relocated "${FIRMWARE_BLOBS[@]}" || exit 1
    fi
    echo ""
    echo "# Security - TEEgris - Firmware"
    WRITE_BLOB_ENTRIES "vendor/tee" "vendor/firmware/tee/$MODEL" relocated "${TEEGRIS_BLOBS[@]}" || exit 1
} > "$PROPRIETARY_FILES_FILE" || exit 1

echo "Generating basic file_context-vendor"
{
    echo "/vendor/tee u:object_r:tee_file:s0"
    for i in "${TEEGRIS_BLOBS[@]}"; do
        echo "/vendor/tee/$i u:object_r:tee_file:s0"
    done
    echo ""
    echo "# Path to model"
    echo "/vendor/firmware/tee/$MODEL u:object_r:tee_file:s0"
    for i in "${TEEGRIS_BLOBS[@]}"; do
        echo "/vendor/firmware/tee/$MODEL/$i u:object_r:tee_file:s0"
    done
} > "$FILE_CONTEXT_FILE" || exit 1

echo "Generating basic fs_config-vendor"
{
    echo "vendor/tee 0 2000 755 capabilities=0x0"
    for i in "${TEEGRIS_BLOBS[@]}"; do
        echo "vendor/tee/$i 0 0 644 capabilities=0x0"
    done
    echo ""
    echo "# Path to model"
    echo "vendor/firmware/tee/$MODEL 0 2000 755 capabilities=0x0"
    for i in "${TEEGRIS_BLOBS[@]}"; do
        echo "vendor/firmware/tee/$MODEL/$i 0 0 644 capabilities=0x0"
    done
} > "$FS_CONFIG_FILE" || exit 1

{
    echo "Android Version: $(cat "$FW_OUT_DIR/android.txt")"
    echo "Board: $BOARD"
    if [[ -n "$BL_LOCK" ]]; then
        echo "Bootloader Lock: $BL_LOCK"
    fi
    echo "Security Patch Level: $(cat "$FW_OUT_DIR/spl.txt")"
    echo "AP version: $LATEST_SHORTVERSION"
    echo "CSC version: $LATEST_CSCVERSION"
} > "$FW_OUT_DIR/versions.txt"

if ! $UPLOAD; then
    exit 0
fi

if [[ -n "$GITHUB_ACTIONS" ]]; then
    git config --local user.email "41898282+github-actions[bot]@users.noreply.github.com" || exit 1
    git config --local user.name "github-actions[bot]" || exit 1
fi

APPEND_CURRENT_FIRMWARE "$CURRENT_FILE" "$FIRMWARE" || exit 1

UPDATE_FILES=("$CURRENT_FILE" "$PROPRIETARY_FILES_FILE" "$FILE_CONTEXT_FILE" "$FS_CONFIG_FILE")
git add -- "${UPDATE_FILES[@]}" || exit 1

COMMIT_ARGS=()
REBASE_ARGS=()
if [[ "$(whoami)" == "Maja" ]]; then
    COMMIT_ARGS=(-s -S)
    REBASE_ARGS=(-S)
fi
if ! git diff --cached --quiet -- "${UPDATE_FILES[@]}"; then
    git commit "${COMMIT_ARGS[@]}" -m "exynos: $MODEL: $LATEST_SHORTVERSION ($CSC)" -- "${UPDATE_FILES[@]}" || exit 1
fi

PUSH_FIRMWARE_UPDATE || exit 1

RELEASE_STATE="$(GET_RELEASE_STATE)" || exit 1
if [[ "$RELEASE_STATE" == "false" ]]; then
    exit 0
fi

RELEASE_NAME="$LATEST_SHORTVERSION - $MODEL - $CSC - $OMC"
RELEASE_ASSETS=("$BL_TAR")
while IFS= read -r i; do
    RELEASE_ASSETS+=("$i")
done < <(find "$FW_DIR" -type f \( -name 'CP*' -o -name 'HOME_CSC*' \))
while IFS= read -r i; do
    RELEASE_ASSETS+=("$i")
done < <(find "$FW_OUT_DIR" -maxdepth 1 -type f -size -2147483647c ! -name '*.txt')

if [[ "$RELEASE_STATE" == "missing" ]]; then
    gh release create "$TAG" "${RELEASE_ASSETS[@]}" "${REPO_ARGS[@]}" \
        --verify-tag --title "$RELEASE_NAME" --notes-file "$FW_OUT_DIR/versions.txt" || exit 1
else
    EXISTING_ASSETS="$(gh release view "$TAG" "${REPO_ARGS[@]}" --json assets \
        --jq '.assets[] | select(.state == "uploaded") | .name')" || exit 1
    for i in "${RELEASE_ASSETS[@]}"; do
        if ! grep -Fxq "${i##*/}" <<< "$EXISTING_ASSETS"; then
            gh release upload "$TAG" "$i" "${REPO_ARGS[@]}" --clobber || exit 1
        fi
    done
    gh release edit "$TAG" "${REPO_ARGS[@]}" --draft=false || exit 1
fi
