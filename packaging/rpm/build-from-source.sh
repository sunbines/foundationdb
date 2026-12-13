#!/usr/bin/env bash
set -euo pipefail

source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
build_dir=${BUILD_DIR:-"$source_dir/build-rpm"}
jobs=${JOBS:-4}
archive_dir=${DEPS_DIR:-"$build_dir/deps"}

if [[ ${1:-} == --help ]]; then
    cat <<'EOF'
Usage: packaging/rpm/build-from-source.sh [extra CMake configure arguments]

Environment:
  BUILD_DIR    Out-of-source build directory (default: build-rpm).
  OUTPUT_DIR   RPM output directory (default: BUILD_DIR/packages).
  DEPS_DIR     Optional cache of upstream tarballs and an isolated mono/bin.
  JOBS         Parallel compilation jobs (default: 4).
  CC, CXX      Optional compiler pair.
EOF
    exit 0
fi

[[ $jobs =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer\n' >&2; exit 2; }
mkdir -p "$build_dir"
build_dir=$(cd "$build_dir" && pwd)
output_dir=${OUTPUT_DIR:-"$build_dir/packages"}
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd)
if [[ -d $archive_dir/mono/bin ]]; then
    export PATH="$archive_dir/mono/bin:$PATH"
fi

for tool in cmake ninja cpack rpmbuild rpm mono mcs python3 flock; do
    command -v "$tool" >/dev/null || { printf 'Missing required build tool: %s\n' "$tool" >&2; exit 1; }
done
exec 9>"$build_dir/.rpm-build.lock"
flock -n 9 || { printf 'Build already running in %s\n' "$build_dir" >&2; exit 1; }

# CMake ExternalProject checks each archive against the upstream pinned hash.
stage_cached_archive() {
    local archive=$1 project=$2 target="$build_dir/$2-prefix/src/$1"
    if [[ -f $archive_dir/$archive ]] && [[ ! $archive_dir/$archive -ef $target ]]; then
        mkdir -p "$build_dir/$project-prefix/src"
        cp -p -- "$archive_dir/$archive" "$target"
    fi
}
stage_cached_archive boost_1_78_0.tar.bz2 boost_targetProject
stage_cached_archive jemalloc-5.2.1.tar.bz2 Jemalloc_project
stage_cached_archive v3.4.0.tar.gz toml11Project
stage_cached_archive msgpack-3.3.0.tar.gz msgpackProject

cmake -S "$source_dir" -B "$build_dir" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    '-DCMAKE_CXX_FLAGS_RELEASE=-O2 -DNDEBUG' \
    -DFDB_RELEASE=OFF -DUSE_LIBCXX=OFF -DUSE_LTO=OFF \
    -DBUILD_C_BINDING=ON -DBUILD_PYTHON_BINDING=OFF -DBUILD_JAVA_BINDING=OFF \
    -DBUILD_GO_BINDING=OFF -DBUILD_RUBY_BINDING=OFF -DBUILD_DOCUMENTATION=OFF \
    -DSSD_ROCKSDB_EXPERIMENTAL=OFF -DGENERATE_DEBUG_PACKAGES=OFF -DBUILD_FLOWBENCH=OFF \
    "$@"

# The upstream non-debuginfo install rules read executable files from packages/bin.
cmake --build "$build_dir" --parallel "$jobs" --target fdb_c \
    strip_only_fdbserver strip_only_fdbcli strip_only_fdbmonitor strip_only_fdbbackup

# Use the upstream install rules for the regular client/server pair.
# CPack interprets a bare RPM release of 0 as unset, so give snapshots an
# explicit release that sorts before the corresponding official release.
revision=$(git -C "$source_dir" rev-parse HEAD | cut -c1-9)
cat >"$build_dir/CPackRPMComponents.cmake" <<EOF
include("$build_dir/packaging/CPackConfig.cmake")
set(CPACK_COMPONENTS_ALL clients-el7 server-el7)
if(CPACK_RPM_PACKAGE_RELEASE STREQUAL "0")
  set(CPACK_RPM_PACKAGE_RELEASE "0.$revision.SNAPSHOT.el7")
endif()
EOF
package_stage=$(mktemp -d "$output_dir/.cpack.XXXXXX")
trap 'rm -rf -- "$package_stage"' EXIT
cpack --config "$build_dir/CPackConfig.cmake" -G RPM -B "$package_stage" \
    -D "CPACK_OUTPUT_FILE_PREFIX=$package_stage" \
    -D "CPACK_PROJECT_CONFIG_FILE=$build_dir/CPackRPMComponents.cmake"

for component in clients server; do
    rpm_files=("$package_stage"/foundationdb-"$component"-*.rpm)
    [[ ${#rpm_files[@]} == 1 && -f ${rpm_files[0]} ]] ||
        { printf 'Expected one FoundationDB %s RPM\n' "$component" >&2; exit 1; }
    rpm_file=${rpm_files[0]}
    [[ $(rpm -qp --queryformat '%{NAME}' "$rpm_file") == "foundationdb-$component" ]] ||
        { printf 'Unexpected RPM name: %s\n' "$rpm_file" >&2; exit 1; }
done

for rpm_file in "$package_stage"/*.rpm; do
    mv -fT -- "$rpm_file" "$output_dir/${rpm_file##*/}"
    mv -fT -- "$rpm_file.sha256" "$output_dir/${rpm_file##*/}.sha256"
    rpm -qp --queryformat '%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n' "$output_dir/${rpm_file##*/}"
    printf '  %s\n' "$output_dir/${rpm_file##*/}"
done
