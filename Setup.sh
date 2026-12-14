#!/usr/bin/env sh
# Usage: ./Setup.sh [Qt|FFmpeg|Libzip|OpenAL|Zstd|TensorFlow|Xcode|CppGen|Release] [x86_64|arm64]
#   Qt|FFmpeg|Libzip|OpenAL|Zstd:
#       Unzips or downloads external libraries into DEV_DIR, then builds them
#   TensorFlow:
#       Reforged: builds TensorFlow Lite for the in-app video motion capture
#       and deploys it to DEV_DIR/TensorFlow/deploy (optional; without it the
#       app still builds and mocap import fails gracefully)
#   Xcode:
#       For Mac OS, generates and opens an Xcode project file
#   CppGen:
#       Generates C++ sources from the GameMaker project and copies modified sprites/shaders
#   Release:
#       Creates a release build and install folder for publishing
#   x86_64|arm64:
#       For Mac OS, sets the target architecture, defaults to system architecture
#   Set SETUP_NON_INTERACTIVE=1 to skip confirmation prompts for CI /
#   non-interactive runs (an existing Qt directory is reused as-is).

set -eu

jobs=8  # Parallel threads when building

if [ -z "${DEV_DIR:-}" ]; then
    echo "DEV_DIR is not set. Example: export DEV_DIR=\"$HOME/Dev\"" >&2
    exit 1
fi

if [ "$#" -gt 2 ]; then
    echo "Usage: $0 [Qt|FFmpeg|Libzip|OpenAL|Zstd|TensorFlow|Xcode|CppGen|Release] [x86_64|arm64]" >&2
    exit 1
fi

action="${1:-Qt}" # Qt is the default action
action_key=$(printf '%s' "$action" | tr '[:upper:]' '[:lower:]')
case "$action_key" in
    qt|ffmpeg|libzip|openal|zstd|tensorflow|xcode|cppgen|release) ;;
    *)
        echo "Unknown action '$action'. Use Qt, FFmpeg, Libzip, OpenAL, Zstd, TensorFlow, Xcode, CppGen or Release." >&2
        exit 1
        ;;
esac

requested_architecture="${2:-}"

script_root=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
cpp_project_directory="$script_root/CppProject"
cppgen_directory="$script_root/CppGen"
generated_directory="$cpp_project_directory/Generated"
external_directory="$cpp_project_directory/External"
source_archive_directory="$external_directory/Sources"
build_xcode_directory="$script_root/build-xcode"
build_release_directory="$script_root/build-release"

case "$(uname -s)" in
    Darwin)
        platform=macos
        external_lib_directory="$external_directory/Mac"
        cppgen_executable="$cppgen_directory/Mac/CppGen"
        macos_arch="${requested_architecture:-$(uname -m)}"
        case "$macos_arch" in
            x86_64) macos_deployment_target=10.15 ;;
            arm64) macos_deployment_target=11.0 ;;
            *)
                echo "Architecture must be x86_64 or arm64 (got: $macos_arch)." >&2
                exit 1
                ;;
        esac
        ;;
    Linux)
        if [ -n "$requested_architecture" ]; then
            echo "The architecture argument is supported only on macOS." >&2
            exit 1
        fi
        platform=linux
        external_lib_directory="$external_directory/Linux"
        cppgen_executable="$cppgen_directory/Linux/CppGen"
        ;;
    *)
        echo "Unsupported operating system: $(uname -s)" >&2
        exit 1
        ;;
    esac

qt_version="5.15.19"
qt_ref="${qt_ref:-v${qt_version}-lts-lgpl}"
ffmpeg_version="5.1.10"
x264_revision="0480cb05"
libzip_version="1.11.4"
openal_version="1.24.3"
zstd_version="1.5.7"

mkdir -p "$DEV_DIR"
dev_directory=$(cd "$DEV_DIR" && pwd -P)
qt_directory="$dev_directory/Qt/$qt_version"
qt_source_directory="$qt_directory/qt5"
qt_build_directory="$qt_directory/build"
qt_install_directory="$qt_directory/install"
ffmpeg_directory="$dev_directory/FFmpeg/ffmpeg-$ffmpeg_version"
x264_directory="$dev_directory/x264/x264-master"
libzip_directory="$dev_directory/Libzip/libzip-$libzip_version"
openal_directory="$dev_directory/OpenAL/openal-soft-$openal_version"
zstd_directory="$dev_directory/Zstd/zstd-$zstd_version"
tensorflow_version="2.19.0"
tensorflow_directory="$dev_directory/TensorFlow/tensorflow-$tensorflow_version"
tensorflow_build_directory="$dev_directory/TensorFlow/build"
tensorflow_deploy_directory="$dev_directory/TensorFlow/deploy"

require_command() {
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "Required command not found: $1" >&2
        exit 1
    fi
}

require_file() {
    if [ ! -f "$1" ]; then
        echo "$2 was not found at $1." >&2
        exit 1
    fi
}

invoke_cppgen() {
    require_file "$cppgen_executable" "CppGen executable"
    if [ ! -x "$cppgen_executable" ]; then
        echo "CppGen executable is not executable: $cppgen_executable" >&2
        exit 1
    fi

    echo "Running CppGen"
    if ! (
        cd "$cppgen_directory"
        "$cppgen_executable" "$script_root" "$cppgen_directory/gml.json" --clean "$@"
    ); then
        echo "CppGen failed." >&2
        exit 1
    fi

    if [ ! -d "$generated_directory" ]; then
        echo "CppGen did not create the generated source directory: $generated_directory" >&2
        exit 1
    fi
}

ensure_generated_sources() {
    # The directory may exist as a placeholder (Generated/.gitignore) in a
    # fresh checkout; only skip CppGen when its outputs are actually present
    if [ -f "$generated_directory/GmlFunc.hpp" ] && [ -f "$generated_directory/Scripts.hpp" ]; then
        return
    fi

    invoke_cppgen
}

ensure_source_archive() {
    if [ "$#" -eq 0 ]; then
        echo "At least one source library is required." >&2
        exit 1
    fi

    for source_library in "$@"; do
        source_library_key=$(printf '%s' "$source_library" | tr '[:upper:]' '[:lower:]')
        case "$source_library_key" in
            ffmpeg) source_names="ffmpeg x264" ;;
            libzip|openal|zstd) source_names=$source_library_key ;;
            *)
                echo "Unknown source library: $source_library" >&2
                exit 1
                ;;
        esac

        for source_name in $source_names; do
            case "$source_name" in
                ffmpeg)
                    archive_name="ffmpeg-$ffmpeg_version.tar.xz"
                    destination_parent="$dev_directory/FFmpeg"
                    target_directory=$ffmpeg_directory
                    source_marker=configure
                    ;;
                x264)
                    archive_name="x264-master-$x264_revision.tar.bz2"
                    destination_parent="$dev_directory/x264"
                    target_directory=$x264_directory
                    source_marker=configure
                    ;;
                libzip)
                    archive_name="libzip-$libzip_version.tar.gz"
                    destination_parent="$dev_directory/Libzip"
                    target_directory=$libzip_directory
                    source_marker=CMakeLists.txt
                    ;;
                openal)
                    archive_name="openal-soft-$openal_version.tar.bz2"
                    destination_parent="$dev_directory/OpenAL"
                    target_directory=$openal_directory
                    source_marker=CMakeLists.txt
                    ;;
                zstd)
                    archive_name="zstd-$zstd_version.tar.gz"
                    destination_parent="$dev_directory/Zstd"
                    target_directory=$zstd_directory
                    source_marker=build/cmake/CMakeLists.txt
                    ;;
            esac

            case "$target_directory" in
                "$ffmpeg_directory"|"$x264_directory"|"$libzip_directory"|"$openal_directory"|"$zstd_directory") ;;
                *)
                    echo "Unexpected source directory request: $target_directory" >&2
                    exit 1
                    ;;
            esac

            if [ -d "$target_directory" ]; then
                echo "Source directory already exists: $target_directory"
            else
                if [ -e "$target_directory" ]; then
                    echo "The expected source directory is occupied by a non-directory path: $target_directory" >&2
                    exit 1
                fi

                require_command tar
                archive_path="$source_archive_directory/$archive_name"
                mkdir -p "$destination_parent"
                echo "Extracting $archive_name into $destination_parent"
                tar -xf "$archive_path" -C "$destination_parent"
                if [ ! -d "$target_directory" ]; then
                    echo "$archive_name did not create the expected directory $target_directory." >&2
                    exit 1
                fi
            fi

            require_file "$target_directory/$source_marker" "$archive_name source marker"
        done
    done
}

remove_build_directory() {
    build_directory=$1
    case "$build_directory" in
        "$dev_directory/Qt/"*|\
        "$dev_directory/FFmpeg/"*|\
        "$dev_directory/x264/"*|\
        "$dev_directory/Libzip/"*|\
        "$dev_directory/OpenAL/"*|\
        "$dev_directory/TensorFlow/"*) ;;
        *)
            echo "Refusing to remove unexpected build directory: $build_directory" >&2
            exit 1
            ;;
    esac
    if [ -e "$build_directory" ]; then
        echo "Removing build directory $build_directory"
        rm -rf -- "$build_directory"
    fi
}

remove_cmake_cache() {
    source_directory=$1
    case "$source_directory" in
        "$libzip_directory"|"$openal_directory") ;;
        *)
            echo "Refusing to remove CMake cache files from unexpected source directory: $source_directory" >&2
            exit 1
            ;;
    esac
    for cache_path in "$source_directory/CMakeCache.txt" "$source_directory/CMakeFiles"; do
        if [ -e "$cache_path" ]; then
            echo "Removing generated CMake cache path $cache_path"
            rm -rf -- "$cache_path"
        fi
    done
}

copy_built_file() {
    source_file=$1
    external_lib_directory=$2
    require_file "$source_file" "Built library"
    mkdir -p "$external_lib_directory"
    cp -f "$source_file" "$external_lib_directory/"
    echo "Copied $(basename "$source_file") to $external_lib_directory"
}

build_ffmpeg() {
    for required_command in make nasm yasm pkg-config; do
        require_command "$required_command"
    done
    
    ffmpeg_directory="$dev_directory/FFmpeg/ffmpeg-$ffmpeg_version"
    ffmpeg_build_directory="$ffmpeg_directory/build"
    ffmpeg_install_directory="$ffmpeg_directory/install"
    x264_directory="$dev_directory/x264/x264-master"
    x264_build_directory="$x264_directory/build"
    x264_install_directory="$x264_directory/install"

    remove_build_directory "$x264_build_directory"
    remove_build_directory "$x264_install_directory"
    remove_build_directory "$ffmpeg_build_directory"
    remove_build_directory "$ffmpeg_install_directory"

    mkdir -p "$x264_build_directory" "$ffmpeg_build_directory"

    if [ "$platform" = "macos" ]; then
        case "$macos_arch" in
            x86_64)
                x264_host=x86_64-apple-darwin
                ffmpeg_arch=x86_64
                ;;
            arm64)
                x264_host=aarch64-apple-darwin
                ffmpeg_arch=aarch64
                ;;
        esac
        macos_target="$macos_arch-apple-macos$macos_deployment_target"
        (
            cd "$x264_build_directory"
            ../configure \
                --prefix="$x264_install_directory" \
                --enable-static \
                --disable-cli \
                --host="$x264_host" \
                --extra-cflags="-target $macos_target" \
                --extra-ldflags="-target $macos_target"
            make -j"$jobs"
            make -j1 install
        )
    else
        (
            cd "$x264_build_directory"
            ../configure \
                --prefix="$x264_install_directory" \
                --enable-static \
                --disable-cli
            make -j"$jobs"
            make -j1 install
        )
    fi

    set -- \
        --prefix="$ffmpeg_install_directory" \
        --disable-autodetect \
        --disable-debug \
        --disable-everything \
        --disable-programs \
        --disable-avdevice \
        --disable-avfilter \
        --disable-postproc \
        --disable-network \
        --disable-doc \
        --disable-htmlpages \
        --disable-vaapi \
        --disable-vdpau \
        --disable-sndio \
        --disable-gnutls \
        --enable-protocol=file \
        "--enable-parser=vorbis,opus,flac,mpegaudio,aac*,h264" \
        "--enable-decoder=mp3,vorbis,opus,flac,wma*,pcm*,mpeg4,aac*" \
        "--enable-demuxer=mp3,wav,ogg,flac,xwma,asf,aac,m*" \
        "--enable-encoder=libx264,wma*,aac*,msmpeg4v*" \
        "--enable-muxer=mp4,mov,asf,h264" \
        --enable-libx264 \
        --enable-gpl \
        --pkg-config-flags=--static
    
    if [ "$platform" = "macos" ]; then
        set -- "$@" \
            --arch="$ffmpeg_arch" \
            --extra-cflags="-arch $macos_arch -mmacosx-version-min=$macos_deployment_target" \
            --extra-ldflags="-arch $macos_arch -mmacosx-version-min=$macos_deployment_target"
    fi

    (
        cd "$ffmpeg_build_directory"
        export PKG_CONFIG_PATH="$x264_install_directory/lib/pkgconfig"
        ../configure "$@"
        make -j"$jobs"
        make -j1 install
    )

    copy_built_file "$x264_install_directory/lib/libx264.a" "$external_lib_directory"
    
    for library in libavcodec.a libavformat.a libavutil.a libswresample.a libswscale.a; do
        copy_built_file "$ffmpeg_install_directory/lib/$library" "$external_lib_directory"
    
    done
}

build_libzip() {
    require_command cmake
    qt_core_library="$qt_install_directory/lib/libQt5Core.a"
    require_file "$qt_core_library" "Qt Core static library"

    libzip_directory="$dev_directory/Libzip/libzip-$libzip_version"
    build_directory="$libzip_directory/build"

    remove_cmake_cache "$libzip_directory"
    remove_build_directory "$build_directory"

    set -- \
        -S "$libzip_directory" -B "$build_directory" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release \
        "-DZLIB_INCLUDE_DIR=$qt_install_directory/include/QtZlib" \
        "-DCMAKE_C_STANDARD_INCLUDE_DIRECTORIES=$qt_install_directory/include;$qt_install_directory/include/QtCore" \
        "-DZLIB_LIBRARY=$qt_core_library" \
        -DENABLE_BZIP2=OFF -DENABLE_LZMA=OFF -DENABLE_ZSTD=OFF \
        -DBUILD_DOC=OFF -DBUILD_EXAMPLES=OFF -DBUILD_OSSFUZZ=OFF -DBUILD_REGRESS=OFF \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TOOLS=OFF -DHAVE_ARC4RANDOM=OFF
    
    if [ "$platform" = "macos" ]; then
        set -- "$@" \
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=$macos_deployment_target" \
            "-DCMAKE_OSX_ARCHITECTURES=$macos_arch"
    fi
    
    cmake "$@"
    cmake --build "$build_directory" --parallel "$jobs"
    copy_built_file "$build_directory/lib/libzip.a" "$external_lib_directory"
}

build_openal() {
    require_command cmake
    
    openal_directory="$dev_directory/OpenAL/openal-soft-$openal_version"
    build_directory="$openal_directory/build"

    remove_cmake_cache "$openal_directory"
    remove_build_directory "$build_directory"

    set -- \
        -S "$openal_directory" -B "$build_directory" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release -DLIBTYPE=STATIC \
        -DALSOFT_EXAMPLES=OFF -DALSOFT_UTILS=OFF -DALSOFT_EAX=OFF \
        -DALSOFT_EMBED_HRTF_DATA=OFF
    
    if [ "$platform" = "macos" ]; then
        set -- "$@" \
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=$macos_deployment_target" \
            "-DCMAKE_OSX_ARCHITECTURES=$macos_arch"
    fi

    cmake "$@"
    cmake --build "$build_directory" --parallel "$jobs"
    copy_built_file "$build_directory/libopenal.a" "$external_lib_directory"
}

build_zstd() {
    require_command cmake
    build_directory="$zstd_directory/build-cmake"
    install_directory="$zstd_directory/install"

    set -- \
        -S "$zstd_directory/build/cmake" -B "$build_directory" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$install_directory" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_SHARED=OFF \
        -DZSTD_BUILD_PROGRAMS=OFF -DZSTD_BUILD_TESTS=OFF -DZSTD_BUILD_CONTRIB=OFF \
        -DZSTD_MULTITHREAD_SUPPORT=OFF -DZSTD_LEGACY_SUPPORT=OFF
    
    if [ "$platform" = "macos" ]; then
        set -- "$@" \
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=$macos_deployment_target" \
            "-DCMAKE_OSX_ARCHITECTURES=$macos_arch"
    fi

    cmake "$@"
    cmake --build "$build_directory" --parallel "$jobs"
    cmake --install "$build_directory"
    
    copy_built_file "$install_directory/lib/libzstd.a" "$external_lib_directory"
}

build_tflite() {
    for required_command in curl tar cmake; do
        require_command "$required_command"
    done

    if [ -f "$tensorflow_deploy_directory/libtensorflow_lite_all.a" ]; then
        echo "TensorFlow Lite deploy already exists at $tensorflow_deploy_directory; reusing it."
        return
    fi

    # Source: the full TensorFlow tree (the lite CMakeLists includes
    # tensorflow/core and compiler/mlir pieces)
    if [ ! -d "$tensorflow_directory" ]; then
        echo "Downloading TensorFlow v$tensorflow_version"
        mkdir -p "$dev_directory/TensorFlow"
        curl -fsSL --retry 3 -o "$dev_directory/TensorFlow/tensorflow.tar.gz" \
            "https://codeload.github.com/tensorflow/tensorflow/tar.gz/refs/tags/v$tensorflow_version"
        tar -xzf "$dev_directory/TensorFlow/tensorflow.tar.gz" -C "$dev_directory/TensorFlow"
        rm -f "$dev_directory/TensorFlow/tensorflow.tar.gz"
    fi
    require_file "$tensorflow_directory/tensorflow/lite/CMakeLists.txt" "TensorFlow source"

    # FetchContent overrides, pinned to the versions the archive build
    # was validated with (and fetched from GitHub, which is reachable
    # everywhere the Setup scripts run)
    if [ ! -d "$dev_directory/TensorFlow/eigen-src" ]; then
        curl -fsSL --retry 3 -o "$dev_directory/TensorFlow/eigen.tar.gz" \
            "https://codeload.github.com/eigen-mirror/eigen/tar.gz/refs/tags/3.4.0"
        mkdir -p "$dev_directory/TensorFlow/eigen-src"
        tar -xzf "$dev_directory/TensorFlow/eigen.tar.gz" -C "$dev_directory/TensorFlow/eigen-src" --strip-components=1
        rm -f "$dev_directory/TensorFlow/eigen.tar.gz"
    fi
    if [ ! -d "$dev_directory/TensorFlow/fft2d-src" ]; then
        curl -fsSL --retry 3 -o "$dev_directory/TensorFlow/fft2d.tar.gz" \
            "https://codeload.github.com/petewarden/OouraFFT/tar.gz/refs/tags/v1.0"
        mkdir -p "$dev_directory/TensorFlow/fft2d-src"
        tar -xzf "$dev_directory/TensorFlow/fft2d.tar.gz" -C "$dev_directory/TensorFlow/fft2d-src" --strip-components=1
        rm -f "$dev_directory/TensorFlow/fft2d.tar.gz"
    fi
    if [ ! -d "$dev_directory/TensorFlow/neon2sse-src" ]; then
        curl -fsSL --retry 3 -o "$dev_directory/TensorFlow/neon2sse.tar.gz" \
            "https://codeload.github.com/intel/ARM_NEON_2_x86_SSE/tar.gz/a15b489e1222b2087007546b4912e21293ea86ff"
        mkdir -p "$dev_directory/TensorFlow/neon2sse-src"
        tar -xzf "$dev_directory/TensorFlow/neon2sse.tar.gz" -C "$dev_directory/TensorFlow/neon2sse-src" --strip-components=1
        rm -f "$dev_directory/TensorFlow/neon2sse.tar.gz"
    fi
    if [ ! -d "$dev_directory/TensorFlow/ml_dtypes-src" ]; then
        require_command git
        git clone -q https://github.com/jax-ml/ml_dtypes "$dev_directory/TensorFlow/ml_dtypes-src"
        (cd "$dev_directory/TensorFlow/ml_dtypes-src" && \
            git checkout -q 00d98cd92ade342fef589c0470379abb27baebe9)
    fi

    echo "Building TensorFlow Lite v$tensorflow_version (about 15 minutes)"
    rm -rf -- "$tensorflow_build_directory"
    set -- \
        -S "$tensorflow_directory/tensorflow/lite" \
        -B "$tensorflow_build_directory" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DTFLITE_ENABLE_XNNPACK=ON \
        -DTFLITE_ENABLE_NNAPI=OFF \
        -DTFLITE_ENABLE_GPU=OFF \
        -DFETCHCONTENT_SOURCE_DIR_EIGEN="$dev_directory/TensorFlow/eigen-src" \
        -DFETCHCONTENT_SOURCE_DIR_FFT2D="$dev_directory/TensorFlow/fft2d-src" \
        -DFETCHCONTENT_SOURCE_DIR_NEON2SSE="$dev_directory/TensorFlow/neon2sse-src" \
        -DFETCHCONTENT_SOURCE_DIR_ML_DTYPES="$dev_directory/TensorFlow/ml_dtypes-src"
    if [ "$platform" = "macos" ]; then
        set -- "$@" -DCMAKE_OSX_ARCHITECTURES=$macos_arch
    fi
    cmake "$@"
    cmake --build "$tensorflow_build_directory" --parallel "$jobs"

    # Deploy: the headers the app includes (the C API tree) + every
    # archive the link needs, merged into ONE archive so the static
    # libraries' circular dependencies (ruy/abseil/cpuinfo) resolve
    # with any linker
    echo "Deploying TensorFlow Lite to $tensorflow_deploy_directory"
    rm -rf -- "$tensorflow_deploy_directory"
    mkdir -p "$tensorflow_deploy_directory/tensorflow/lite"
    cp -R "$tensorflow_directory/tensorflow/lite/." "$tensorflow_deploy_directory/tensorflow/lite/"
    # tensorflow/lite/core/c/c_api_types.h includes a header from the
    # compiler tree - ship it with the deploy so -I <deploy> suffices
    mkdir -p "$tensorflow_deploy_directory/tensorflow/compiler/mlir/lite/core/c"
    cp -R "$tensorflow_directory/tensorflow/compiler/mlir/lite/core/c/." \
        "$tensorflow_deploy_directory/tensorflow/compiler/mlir/lite/core/c/"
    cp "$tensorflow_directory/LICENSE" "$tensorflow_deploy_directory/LICENSE"

    member_archives=""
    for archive in \
        "$tensorflow_build_directory/libtensorflow-lite.a" \
        "$tensorflow_build_directory/libxnnpack-delegate.a" \
        "$tensorflow_build_directory/_deps/abseil-cpp-build/absl/base/libabsl_spinlock_wait.a" \
        "$tensorflow_build_directory/_deps/cpuinfo-build/libcpuinfo.a" \
        "$tensorflow_build_directory/_deps/cpuinfo-build/libcpuinfo_internals.a" \
        "$tensorflow_build_directory/pthreadpool/libpthreadpool.a" \
        "$tensorflow_build_directory/_deps/ruy-build/ruy/libruy_ctx.a"
    do
        member_archives="$member_archives $archive"
    done
    # abseil/ruy/xnnpack produce many archives: take them all via globs
    for archive in \
        "$tensorflow_build_directory"/_deps/abseil-cpp-build/absl/*/*.a \
        "$tensorflow_build_directory"/_deps/ruy-build/ruy/*.a \
        "$tensorflow_build_directory"/_deps/ruy-build/ruy/profiler/*.a \
        "$tensorflow_build_directory"/_deps/xnnpack-build/libXNNPACK.a \
        "$tensorflow_build_directory"/_deps/xnnpack-build/libmicrokernels-prod.a \
        "$tensorflow_build_directory"/_deps/farmhash-build/libfarmhash.a \
        "$tensorflow_build_directory"/_deps/fft2d-build/libfft2d_fftsg.a \
        "$tensorflow_build_directory"/_deps/fft2d-build/libfft2d_fftsg2d.a \
        "$tensorflow_build_directory"/_deps/flatbuffers-build/libflatbuffers.a \
        "$tensorflow_build_directory"/_deps/gemmlowp-build/libeight_bit_int_gemm.a
    do
        [ -f "$archive" ] && member_archives="$member_archives $archive"
    done

    combined="$tensorflow_deploy_directory/libtensorflow_lite_all.a"
    if [ "$(uname)" = "Darwin" ]; then
        # macOS ar is BSD-flavored and has no MRI script mode (-M);
        # libtool -static is the canonical way to combine archives
        libtool -static -o "$combined" $member_archives
    else
        printf 'CREATE %s\n' "$combined" > "$dev_directory/TensorFlow/ar.mri"
        for archive in $member_archives; do
            printf 'ADDLIB %s\n' "$archive" >> "$dev_directory/TensorFlow/ar.mri"
        done
        printf 'SAVE\nEND\n' >> "$dev_directory/TensorFlow/ar.mri"
        ar -M < "$dev_directory/TensorFlow/ar.mri"
        rm -f "$dev_directory/TensorFlow/ar.mri"
    fi
    require_file "$combined" "merged TensorFlow Lite archive"

    echo "TensorFlow Lite deployed: $combined"
}

build_qt() {
    for required_command in git perl make clang clang++; do
        require_command "$required_command"
    done

    case "$platform" in
        macos) qt_platform=macx-clang ;;
        linux) qt_platform=linux-clang ;;
    esac

    if [ -d "$qt_directory" ]; then
        if [ -n "${SETUP_NON_INTERACTIVE:-}" ]; then
            echo "Qt directory already exists at $qt_directory; reusing it (SETUP_NON_INTERACTIVE is set)."
            exit 0
        fi
        printf 'A Qt directory already exists at %s. Erase it and continue? [Y]es/[N]o ' "$qt_directory"
        if ! read -r answer; then
            exit 0
        fi
        case "$answer" in
            [Yy]|[Yy][Ee][Ss])
                remove_build_directory "$qt_directory"
                ;;
            *)
                exit 0
                ;;
        esac
    fi

    mkdir -p "$qt_directory"

    echo "Cloning Qt $qt_ref for $platform into $qt_source_directory"
    git clone --branch "$qt_ref" --depth 1 https://code.qt.io/qt/qt5.git "$qt_source_directory"

    (cd "$qt_source_directory" && perl init-repository --module-subset=qtbase)
    
    remove_build_directory "$qt_build_directory"
    remove_build_directory "$qt_install_directory"
    mkdir -p "$qt_build_directory"

    set -- \
        -platform "$qt_platform" \
        -prefix "$qt_install_directory" \
        -opensource -confirm-license \
        -release -static \
        -opengl desktop \
        -qt-libpng -qt-libjpeg -qt-zlib -qt-harfbuzz -qt-pcre -qt-doubleconversion \
        -no-feature-textmarkdownreader -no-feature-textmarkdownwriter -no-feature-bearermanagement \
        -no-libinput -no-libmd4c -no-icu -no-dbus -no-glib -no-cups \
        -nomake tests -nomake examples -nomake tools

    if [ "$platform" = "macos" ]; then
        set -- "$@" \
            "QMAKE_APPLE_DEVICE_ARCHS=$macos_arch" \
            "QMAKE_MACOSX_DEPLOYMENT_TARGET=$macos_deployment_target"
    else
        set -- "$@" \
            -openssl-linked -xcb -xcb-xlib -bundled-xcb-xinput
    fi

    (
        cd "$qt_build_directory"
        "$qt_source_directory/configure" "$@"
        make -j"$jobs"
        make install
    )
    echo "Qt $qt_ref for $platform was installed to $qt_install_directory"
}

case "$action_key" in
    qt)
        ensure_generated_sources
        ensure_source_archive FFmpeg OpenAL Libzip Zstd
        build_qt
        ;;
    ffmpeg)
        ensure_source_archive FFmpeg
        build_ffmpeg
        ;;
    libzip)
        ensure_source_archive Libzip
        build_libzip
        ;;
    openal)
        ensure_source_archive OpenAL
        build_openal
        ;;
    zstd)
        ensure_source_archive Zstd
        build_zstd
        ;;
    tensorflow)
        build_tflite
        ;;
    xcode)
        if [ "$platform" = "linux" ]; then
            echo "The Xcode action is supported only on Mac OS." >&2
            exit 1
        fi
        ensure_generated_sources
        cmake \
            -S "$cpp_project_directory" -B "$build_xcode_directory" -G "Xcode" \
            -DCMAKE_OSX_ARCHITECTURES=$macos_arch
        open "$build_xcode_directory/Mine-imator.xcodeproj"
        ;;
    cppgen)
        invoke_cppgen
        ;;
    release)
        ensure_generated_sources
        build_tflite
        if [ "$platform" = "macos" ]; then
            cmake \
                -S "$cpp_project_directory" -B "$build_release_directory" \
                -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release \
                -DCMAKE_OSX_ARCHITECTURES=$macos_arch
        else
            cmake \
                -S "$cpp_project_directory" -B "$build_release_directory" \
                -G "Unix Makefiles" -DCMAKE_BUILD_TYPE=Release
        fi
        # Surface the actual compiler/linker diagnostics on failure (the
        # parallel make noise buries them). NOTE: this script runs under
        # POSIX sh (dash) - no pipefail, so capture to a file and replay.
        if cmake --build "$build_release_directory" --parallel "$jobs" \
                > "$dev_directory/release-build.log" 2>&1; then
            cat "$dev_directory/release-build.log"
        else
            cat "$dev_directory/release-build.log"
            detail=$(grep -E "undefined reference|cannot find|error:|Error [0-9]|fatal" \
                "$dev_directory/release-build.log" | head -n 12 | tr '\n' ' ' || true)
            echo "Release build failed: ${detail:-no diagnostics captured}" >&2
            exit 1
        fi
        cmake \
            --install "$build_release_directory"
        ;;
esac
