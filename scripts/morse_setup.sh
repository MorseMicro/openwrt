#!/bin/bash
#
# Copyright (C) 2022 Morse Micro Pty Ltd. All rights reserved.
#

set -ue -o pipefail

DEFAULT_CACHE_LOC=/opt/openwrt

error_handler() {
    2>&1 echo "SETUP FAILED: error $? on line ${BASH_LINENO[0]} from: ${BASH_COMMAND}"
}

trap error_handler ERR

usage(){
    cat << EOF

This MorseMicro script provides help automating the initialization of OpenWRT build.
Make sure you run this script from the top directory of OpenWRT!

NB If you want to put toolchains/downloads in a common location so they can
be shared between checkouts of the repository and enable ccache, do:

    sudo mkdir -p $DEFAULT_CACHE_LOC && sudo chown -R "$(id -u):$(id -g)" $DEFAULT_CACHE_LOC

You can then automatically download and use toolchains in this location
by using the -E option.

Usage:
    ${0} <options>
        options:
            -i                      initializes openwrt by updating/installing feeds

            -b <board>              assembles config based on diffconfigs in target board folder.

            -a                      compile all kmods (i.e. even those not in the image). This is useful
                                    if you plan to publish the kmods on a publicly accessible server,
                                    usually specified via CONFIG_VERSION_REPO_CUSTOM

            -m                      minimal diffconfig. Includes only target_diffconfig when selecting
                                    files from the board config. Often combined with '-x'
                                    for custom configurations.

            -x                      Apply extra diffconfig options in common_extra. One of these is
                                    'debug' (no minification, use local git-src if linked, etc.).

            -g                      Override the source of a package to use a git-src tree.
                                    Format is <PKG_NAME>:<git path>. (-g morse_driver:../morse_driver/)
                                    Can be specified multiple times.

            -p                      Override the source of a package to build in place in a
                                    local directory (pkg-src). Unlike -g, the build happens
                                    inside that directory rather than a copy of it, so edits
                                    are picked up directly and build output lands there too.
                                    Format is <PKG_NAME>:<path>. (-p hostapd_s1g:../hostap/)
                                    Can be specified multiple times.

            -l <target>             loads selected target defconfig [deprecated]

            -s <target>             saves your current menuconfig from .config to a defconfig.
                                    (this option overwrites pre-existing files!) [deprecated]

            -e <toolchain_path>     use the toolchain specified at <toolchain_path>

            -E                      automatically download and use a toolchain from VERSION_REPO;
                                    if the toolchain already exists at the specified location, it won't
                                    be redownloaded. By default, it will look in $DEFAULT_CACHE_LOC
                                    (+ correct architecture), unless -e specifies a different path.
                                    If you wish to use an already downloaded toolchain with a later
                                    run of morse_setup.sh, you should specify -E again.

        eg.:
            ${0} -i -b ekh03v4
            ${0} -m -x debug -b ekh01

EOF
    echo -e "Available extra (-x) options:\n"
    ls -1 boards/common_extras | sed 's/\(.*\)_diffconfig/  \1/'
    echo
    echo -e "Available board (-b) options (can use build name or individual targets):\n"
    for b in boards/*; do
        if [ -e "$b/target_diffconfig" ]; then
            echo "  $(basename $b)"
            sed -n 's/CONFIG_TARGET_.*_DEVICE_\(\([^_]*\)_\)\?\(.*\)=y/\2 \3/p' $b/target_diffconfig | awk '{if (NF==1) print "    "$1" ("$1")"; else print "    "$2" ("$1" "$2")"}'
            echo
        fi
    done
exit "${1}"
}

CONFIG_ALL_KMODS='
CONFIG_ALL_KMODS=y
CONFIG_ALL_NONSHARED=y

# We explicity disable kmod-pf-ring here as it does not compile
# in the upstream. See issue 23621:
# https://github.com/openwrt/packages/issues/23621
CONFIG_PACKAGE_kmod-pf-ring=n
'

download_toolchain(){
    INSTALL_PATH="${1:-}"
    mkdir -p tmp
    mkdir -p tmp/dl
    gcc_vers="$(sed -nE 's/^CONFIG_GCC_VERSION=\"([^\"]+)\"/\1/p' .config)"
    arch="$(sed -nE 's/^CONFIG_ARCH=\"([^\"]+)\"/\1/p' .config)"
    cpu_type="$(sed -nE 's/^CONFIG_CPU_TYPE=\" *([^\"]*)\"/\1/p' .config)"
    arch_suffix=''
    if [ -n "$cpu_type" ]; then
        arch_suffix="_${cpu_type}"
    fi
    libc="$(sed -nE 's/^CONFIG_LIBC=\"([^\"]+)\"/\1/p' .config)"
    base_url="$(sed -nE 's/^CONFIG_VERSION_REPO=\"([^\"]+)\"/\1/p' .config)"
    vers=${base_url%%/}
    vers=${vers##http*/}
    libc_suffix=
    if grep -q '^CONFIG_arm=y' .config; then
        libc_suffix=_eabi
    fi
    toolchain_archive="openwrt-toolchain-${vers}-${target}-${subtarget}_gcc-${gcc_vers}_${libc}${libc_suffix}.Linux-x86_64"

    if [ -z "${INSTALL_PATH}" ]; then
        # build_dir is based on the target, but the external toolchains
        # include the subtarget (e.g. ramips vs ramips_mt7621).
        # This causes cmake to be very unhappy about toolchain changing,
        # invalidating caches and then losing arguments and picking up
        # the wrong libraries (CMAKE_FIND_ROOT_PATH is lost).
        # So we assume that the subtarget toolchains are interchangeable,
        # which is currently true.
        INSTALL_PATH="${DEFAULT_CACHE_LOC}/toolchain-${vers}-${arch}${arch_suffix}_gcc-${gcc_vers}_${libc}${libc_suffix}"
    fi
    [ ! -d "${INSTALL_PATH}" ] && mkdir -p "${INSTALL_PATH}"
    SUB_FOLDER="${toolchain_archive}/toolchain-${arch}${arch_suffix}_gcc-${gcc_vers}_${libc}${libc_suffix}"
    TOOLCHAIN_PATH=${INSTALL_PATH}

    echo "Toolchain will be installed into ${TOOLCHAIN_PATH}"

    if [ ! -d "${TOOLCHAIN_PATH}/bin" ]; then
        if [ ! -f "tmp/dl/${toolchain_archive}.tar.zst" ]; then
            wget -P tmp/dl "${base_url}/targets/${target}/${subtarget}/${toolchain_archive}.tar.zst"
        fi

        tar -xf "tmp/dl/${toolchain_archive}.tar.zst" -C ${INSTALL_PATH} ${SUB_FOLDER} --strip-components=2

        echo "${toolchain_archive}.tar.zst extracted to ${TOOLCHAIN_PATH}"
    else
        echo "Using existing toolchain in ${TOOLCHAIN_PATH}"
    fi
}

patch_feeds_packages(){
    PATCHES_DIR="patches"

    # Check if the patches directory exists
    if [ ! -d "$PATCHES_DIR" ]; then
        echo "Error: The patches directory '$PATCHES_DIR' does not exist."
        exit 1
    fi

    # Iterate over all patch files in the patches directory
    for patch_file in "$PATCHES_DIR"/*.patch; do
        if [ -e "$patch_file" ]; then
            echo "Applying patch: $patch_file"
            if patch -N -p1 < "$patch_file"; then
                echo "Patch applied successfully."
            fi
        fi
    done

    echo "All patches applied successfully."
}


# Remove and recreate the symlinks in a source override directory (git-src or
# pkg-src). Only symlinks are removed, so we don't destroy any user content.
link_src_overrides(){
    local dir="${1}"
    shift

    mkdir -p "./${dir}/"
    find "./${dir}/" -maxdepth 1 -type l -exec rm -v {} \;
    for override in "$@"; do
        package=$(echo "$override" | cut -f1 -d:)
        path=$(echo "$override" | cut -f2 -d:)
        ln -vfrs "$path" "${dir}/$package"
    done
}


# script has to run from openwrt top
if [ "$(realpath "$0")" != "$(realpath -q ./scripts/morse_setup.sh)" ]; then
    echo 'Error: must run morse_setup.sh from main OpenWrt dir (i.e. ./scripts/morse_setup.sh).'
    exit 1
fi

ALL_KMODS=
MINIMAL=
INITIALIZE=
EXTRAS=
EXT_TOOLCHAIN=
DOWNLOAD_TOOLCHAIN=
TOOLCHAIN_PATH=
GIT_SRC_OVERRIDES=( )
PKG_SRC_OVERRIDES=( )
MODE=""

while getopts ":l:s:b:x:g:p:ie:Emha" OPT; do
    case "${OPT}" in
        a)
            ALL_KMODS=1
            ;;
        b)
            MODE=${OPT}
            BOARD="${OPTARG}"
            ;;
        e)
            EXT_TOOLCHAIN=1
            TOOLCHAIN_PATH="${OPTARG}"
            ;;
        E)
            EXT_TOOLCHAIN=1
            DOWNLOAD_TOOLCHAIN=1
            ;;
        l|s)
            MODE="${OPT}"
            TARGET_DEFCONFIG="${OPTARG}"
            ;;
        i)
            INITIALIZE=1
            ;;
        m)
            MINIMAL=1
            ;;
        x)
            EXTRAS="$EXTRAS $OPTARG"
            ;;
        g)
            GIT_SRC_OVERRIDES+=( "$OPTARG" )
            ;;
        p)
            PKG_SRC_OVERRIDES+=( "$OPTARG" )
            ;;
        h)
            usage 0
            ;;
        *)
            usage 1
            ;;
    esac
done
shift $((OPTIND-1))

# gotta have a target if saving/loading
if [ "${MODE}" ] &&  [ -z "${TARGET_DEFCONFIG+x}" ] && [ -z "${BOARD+x}" ]; then
    usage 1
fi

if [ -z "$MODE" ] && [ -z "$INITIALIZE" ]; then
    usage 1
fi

if [ "$DOWNLOAD_TOOLCHAIN" = 1 ]; then
    CHECK_PATH=$DEFAULT_CACHE_LOC
    if [ -n "$TOOLCHAIN_PATH" ]; then
        CHECK_PATH=$TOOLCHAIN_PATH
    fi
    if [ ! -w "$CHECK_PATH" ]; then
        echo "Aborting as ${CHECK_PATH} isn't writable for toolchain download. Make sure the directory exists and is writable:"
        echo "    sudo mkdir -p $CHECK_PATH && sudo chown -R $(id -u):$(id -g) $CHECK_PATH"
        exit 1
    fi
fi

if [ ! -w "${DEFAULT_CACHE_LOC}" ]; then
    echo "WARNING: ${DEFAULT_CACHE_LOC} isn't writable; will not store ccache or downloads outside this repository."
fi

if [ "${INITIALIZE}" ]; then
    ./scripts/feeds update -a
    #patch packages if necessary and re-create index files
    patch_feeds_packages
    ./scripts/feeds update -i
    ./scripts/feeds install -a
fi

case "${MODE}" in
    b)
        if [ ! -d "boards/${BOARD}" ]; then
            FOUND_MULTIPROFILE_TARGET=0
            for b in boards/*; do
                if [ -e "$b/target_diffconfig" ]; then
                    if sed -n 's/CONFIG_TARGET_.*_DEVICE_\(\([^_]*\)_\)\?\(.*\)=y/\3/p' $b/target_diffconfig | grep -qxF "$BOARD"; then
                        b="$(basename "$b")"
                        echo "No boards/$BOARD, but '$BOARD' will be built by boards/$b"
                        FOUND_MULTIPROFILE_TARGET=1
                        BOARD="$b"
                    fi
                fi
            done
            if [ "$FOUND_MULTIPROFILE_TARGET" = 0 ]; then
                echo "Error: No ${BOARD} board"
                usage 1
            fi
        fi

        echo "Using ${BOARD}"

        if [ "${BOARD}" = "common" ] || [ "${BOARD}" = "common_extras" ]; then
            echo "${BOARD} is not a board!"
            usage 1
        fi

        for file in ./boards/"${BOARD}"/*_diffconfig; do
            if ! [ "$(basename "$file")" = target_diffconfig ]; then
                if ! [ -h "$file" ]; then
                    echo "${file} is not a symlink; aborting."
                    usage 1
                fi
            fi
        done

        (
            if [ -w "$DEFAULT_CACHE_LOC" ]; then
                echo "CONFIG_DOWNLOAD_FOLDER=\"$DEFAULT_CACHE_LOC/dl\""
                echo "CONFIG_CCACHE_DIR=\"$DEFAULT_CACHE_LOC/ccache\""
            fi

            for f in ./boards/common/*_diffconfig; do
                cat "$f"; echo
            done

            if [ "${MINIMAL}" != 1 ]; then
                for f in ./boards/"${BOARD}"/*_diffconfig; do
                    if [ $(basename "$f") != target_diffconfig ]; then
                        cat "$f"; echo
                    fi
                done
            fi

            if [ "${ALL_KMODS}" = 1 ]; then
                echo "$CONFIG_ALL_KMODS"
            fi

            for extra in $EXTRAS; do
                cat "./boards/common_extras/${extra}_diffconfig"
                echo
            done

            cat "./boards/${BOARD}/target_diffconfig"
            echo
        ) > .config

        COMMIT_HASH=$(git rev-parse --short=6 HEAD 2> /dev/null || true)
        # If we're not on an official tag, change to the current hash/time.
        # This avoids people thinking they have a 'real' version, particularly when
        # master has bumped version but none of the key new features are in yet,
        # and will catch most naive open source builds as well.
        if [ -n "$COMMIT_HASH" ]; then
            sed -i "s/^CONFIG_VERSION_CODE=\"Morse-.*-dev\"$/CONFIG_VERSION_CODE=\"Morse-$(date +%y%m%d)-$COMMIT_HASH\"/" .config
        fi

        # Append the board name to the custom release repository URL so each board
        # publishes/consumes feeds under its own sub-path, e.g.
        # https://repo.apps.morsemicro.com/openwrt/releases/${version}/${BOARD}.
        # Only applied when CONFIG_VERSION_REPO_CUSTOM has a non-empty value.
        sed -i "s#^CONFIG_VERSION_REPO_CUSTOM=\"\(..*\)\"#CONFIG_VERSION_REPO_CUSTOM=\"\1/${BOARD}\"#" .config

        echo Make defconfig...
        KCONFIG_WARN_UNKNOWN_SYMBOLS=1 KCONFIG_WERROR=1 make defconfig

        link_src_overrides git-src "${GIT_SRC_OVERRIDES[@]}"
        link_src_overrides pkg-src "${PKG_SRC_OVERRIDES[@]}"

        if [ "${EXT_TOOLCHAIN}" = "1" ]; then
            read -r target subtarget <<<"$(sed -nE 's/^CONFIG_TARGET_([a-z0-9]+)_([a-z0-9]+)=y/\1 \2/p' "boards/${BOARD}/target_diffconfig")"
            if [ "${DOWNLOAD_TOOLCHAIN}" = "1" ]; then
                download_toolchain "${TOOLCHAIN_PATH:-}"
            fi

            echo "Adding external toolchain ${TOOLCHAIN_PATH}"
            ./scripts/ext-toolchain.sh --toolchain "${TOOLCHAIN_PATH}" \
                        --overwrite-config --config "${target}/${subtarget}"
        fi

        ;;
    s)
        ./scripts/diffconfig.sh > "${TARGET_DEFCONFIG}"
        ;;
    l)
        echo "Using legacy load of defconfig!"
        if [ -f "${TARGET_DEFCONFIG}" ]; then
            cp "${TARGET_DEFCONFIG}" .config
        else
            echo "Selected target defconfig was not found!" 1>&2
            exit 2
        fi
        KCONFIG_WARN_UNKNOWN_SYMBOLS=1 KCONFIG_WERROR=1 make defconfig
        ;;
esac
