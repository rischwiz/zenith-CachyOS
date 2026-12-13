#!/bin/bash
set -e

# Version requirements - centralized for easy maintenance
cmake_min="4.0.0"
target_cmake_version="4.3.0"
doxygen_min="1.10.0"
_doxygen_min="${doxygen_min//\./_}"  # Convert dots to underscores for URL
doxygen_max="1.12.0"
default_cuda_version="13.1.1"
default_cuda_build="590.48.01"

# Default value for arguments
appimage_build=0
cuda_version="$default_cuda_version"
cuda_build="$default_cuda_build"
cuda_patches=0
cuda_system_package=0
cuda_system_package_name=""
force_cuda_runfile=0
num_processors=$(nproc)
num_processors_set=0
publisher_name="Third Party Publisher"
publisher_website=""
publisher_issue_url="https://github.com/jacksonpate/zenith/issues"
skip_cleanup=0
skip_cuda=0
skip_libva=0
skip_package=0
sudo_cmd="sudo"
ubuntu_test_repo=0
step="all"

# constants
AARCH64="aarch64"
DOXYGEN="doxygen"

function setup_cuda_system_package_environment() {
  if [[ "$cuda_system_package" == 1 ]]; then
    # Ubuntu CUDA 13 packages install nvcc here but do not add it to PATH.
    local cuda_bin_path
    cuda_bin_path="$(cuda_system_toolkit_path)/bin"
    if [[ ":${PATH}:" != *":${cuda_bin_path}:"* ]]; then
      export PATH="${cuda_bin_path}:${PATH}"
    fi
  fi
  return 0
}

function cuda_system_toolkit_path() {
  local cuda_minor_version="${cuda_version%.*}"
  echo "/usr/local/cuda-${cuda_minor_version}"
}

function cuda_target_dir() {
  if [[ "$architecture" == "${AARCH64}" ]]; then
    echo "sbsa-linux"
  else
    echo "x86_64-linux"
  fi
}

function cuda_math_functions_patch_applied() {
  local cuda_toolkit_path=$1
  local math_functions_file
  math_functions_file="${cuda_toolkit_path}/targets/$(cuda_target_dir)/include/crt/math_functions.h"

  if [[ ! -f "$math_functions_file" ]]; then
    return 1
  fi

  grep -Fq "rsqrt(double x) noexcept (true)" "$math_functions_file" && \
    grep -Fq "rsqrtf(float x) noexcept (true)" "$math_functions_file" && \
    grep -Fq "__func__(double rsqrt(double a) noexcept (true));" "$math_functions_file" && \
    grep -Fq "__func__(float rsqrtf(float a) noexcept (true));" "$math_functions_file"
}

function apply_cuda_patches() {
  local cuda_toolkit_path=$1

  if [[ "$cuda_patches" != 1 ]]; then
    return 0
  fi

  if [[ ! -d "$cuda_toolkit_path" ]]; then
    echo "CUDA toolkit path not found: $cuda_toolkit_path"
    return 1
  fi

  if cuda_math_functions_patch_applied "$cuda_toolkit_path"; then
    echo "CUDA math_functions.h patch already applied"
    return 0
  fi

  echo "Applying CUDA patches"
  local patch_dir="${script_dir}/../packaging/linux/patches/${architecture}"
  local patch_file=""

  # Select the patch based on the CUDA major version, not the distro version.
  # see https://forums.developer.nvidia.com/t/error-exception-specification-is-incompatible-for-cospi-sinpi-cospif-sinpif-with-glibc-2-41/323591/3
  local cuda_major="${cuda_version%%.*}"
  if [[ "${cuda_major}" -eq 12 ]]; then
    # CUDA 12.x: the extern declarations lack noexcept(true); add it to match glibc 2.41.
    patch_file="${patch_dir}/cuda-12-math_functions.patch"
  elif [[ "${cuda_major}" -eq 13 ]]; then
    # CUDA 13.x: the extern declarations already have noexcept(true), but the __func__()
    # macro invocations at the bottom still lack it, causing a redeclaration conflict.
    patch_file="${patch_dir}/cuda-13-math_functions.patch"
  else
    echo "Warning: no math_functions.h patch available for CUDA ${cuda_major}.x, skipping."
  fi

  if [[ -n "$patch_file" ]]; then
    if [[ -f "$patch_file" ]]; then
      echo "Applying patch: $patch_file"
      ${sudo_cmd} patch -p2 \
        --backup \
        --directory="$cuda_toolkit_path" \
        --verbose \
        < "$patch_file"
    else
      echo "Patch file not found: $patch_file"
    fi
  else
    echo "No CUDA patch required for ${distro} ${version}"
  fi
}

# Reusable function to detect nvcc path
function detect_nvcc_path() {
  local nvcc_path=""

  # First check for system-installed CUDA
  nvcc_path=$(command -v nvcc 2>/dev/null) || true
  if [[ -n "$nvcc_path" ]]; then
    echo "$nvcc_path"
    return 0
  fi

  # Arch's cuda package installs here and adds it to PATH only in login shells
  if [[ "$distro" == "arch" ]] && [[ -x "/opt/cuda/bin/nvcc" ]]; then
    echo "/opt/cuda/bin/nvcc"
    return 0
  fi

  # Then check for locally installed CUDA in build directory
  if [[ -f "${build_dir}/cuda/bin/nvcc" ]]; then
    echo "${build_dir}/cuda/bin/nvcc"
    return 0
  fi

  # No CUDA found
  return 1
}

# Reusable function to setup NVM environment
function setup_nvm_environment() {
  # Only setup NVM if it should be used for this distro
  if [[ "$nvm_node" == 1 ]]; then
    # Check if NVM is installed and source it
    if [[ -f "$HOME/.nvm/nvm.sh" ]]; then
      # shellcheck source=/dev/null
      source "$HOME/.nvm/nvm.sh"
      # Use the default node version installed by NVM
      nvm use default 2>/dev/null || nvm use node 2>/dev/null || true
      echo "Using NVM Node.js version: $(node --version 2>/dev/null || echo 'not available')"
      echo "Using NVM npm version: $(npm --version 2>/dev/null || echo 'not available')"
    else
      echo "NVM not found, using system Node.js if available"
    fi
  fi
  return 0
}

# Select the compiler. Distros that need a specific gcc set gcc_version and get gcc-<version>;
# Arch builds with its current system gcc, as its packages do.
function set_compiler_env() {
  if [[ -n "$gcc_version" ]]; then
    export CC="gcc-${gcc_version}"
    export CXX="g++-${gcc_version}"
  else
    export CC="gcc"
    export CXX="g++"
  fi
  return 0
}

# The host compiler for nvcc. Arch's cuda package has at times pinned an older gcc (gcc13,
# gcc14, ...) that nvcc requires; when it does, use that one rather than the system gcc.
function cuda_host_compiler() {
  if [[ "$distro" == "arch" ]]; then
    local pinned
    pinned=$(LC_ALL=C pacman -Qi cuda 2>/dev/null | grep -Pom1 '^Depends On\s*:.*\bgcc\K[0-9]+\b' || true)
    if [[ -n "$pinned" ]]; then
      echo "gcc-${pinned}"
      return 0
    fi
  fi
  echo "${CC}"
  return 0
}

# Version for the Arch package. pkgver may not contain '-', so instead of the "-<sha>" suffix
# build_version.cmake would add, use Arch's VCS form: <version>.r<commits>.g<sha>. The project's
# old v0.x tags are inherited from upstream Sunshine and name unrelated commits, so the base is
# the version CMakeLists.txt declares, and only an exact v<version> tag on HEAD drops the suffix.
function arch_package_version() {
  local repo_dir=$1
  local base
  base=$(sed -n 's/^project([^ ]* VERSION \([0-9][0-9.]*\).*/\1/p' "${repo_dir}/CMakeLists.txt" | head -n1)
  if [[ -z "$base" ]]; then
    echo "Could not read the project version from ${repo_dir}/CMakeLists.txt" >&2
    return 1
  fi

  local head tag_commit
  head=$(git -C "$repo_dir" rev-parse HEAD)
  tag_commit=$(git -C "$repo_dir" rev-parse -q --verify "refs/tags/v${base}^{commit}" 2>/dev/null || true)
  if [[ "$tag_commit" == "$head" ]]; then
    echo "$base"
  else
    echo "${base}.r$(git -C "$repo_dir" rev-list --count HEAD).g$(git -C "$repo_dir" rev-parse --short=7 HEAD)"
  fi
  return 0
}

function _usage() {
  local exit_code=$1

  cat <<EOF
This script installs the dependencies and builds the project.
The script is intended to be run on a Debian-based, Fedora-based or Arch-based system.

On Arch-based systems (Arch Linux, CachyOS, EndeavourOS, Manjaro, ...) the package is built with
makepkg from packaging/linux/Arch/PKGBUILD, so run the script as a normal user with sudo rights,
not as root. The "all" step installs the dependencies and builds the package with makepkg, which
does its own configure and build; pass --skip-package for a development build in ./build instead.
CUDA comes from the distro's cuda package rather than the NVIDIA runfile, and is skipped on
aarch64, where Arch Linux ARM does not package it. makepkg builds the last commit: uncommitted
changes are not included in the package.

Usage:
  $0 [options]

Options:
  -h, --help               Display this help message.
  -s, --sudo-off           Disable sudo command.
  --appimage-build         Compile for AppImage, this will not create the AppImage, just the executable.
  --cuda-patches           Apply cuda patches. Enabled automatically on Ubuntu 26.04.
  --cuda-runfile           Force CUDA installation from the NVIDIA runfile.
  --cuda-system-package=*  The CUDA package to install when system CUDA is enabled.
                           Default for Ubuntu 26.04 is cuda-toolkit-13-1.
  --num-processors         The number of processors to use for compilation. Default is the value of 'nproc'.
  --publisher-name         The name of the publisher (not developer) of the application.
  --publisher-website      The URL of the publisher's website.
  --publisher-issue-url    The URL of the publisher's support site or issue tracker.
                           If you provide a modified version of Sunshine, we kindly request that you use your own url.
  --skip-cleanup           Do not restore the original gcc alternatives, or the math-vector.h file.
  --skip-cuda              Skip CUDA installation.
  --skip-libva             Skip libva installation. This will automatically be enabled if passing --appimage-build.
  --skip-package           Skip creating the DEB, RPM, or Arch package.
  --ubuntu-test-repo       Install ppa:ubuntu-toolchain-r/test repo on Ubuntu.
  --step                   Which step(s) to run: deps, cmake, validation, build, package, cleanup, or all (default: all)

Steps:
  deps                     Install dependencies only
  cmake                    Run cmake configure only
  validation               Run validation commands only
  build                    Build the project only
  package                  Create packages only (on Arch: configure the PKGBUILD and run makepkg)
  cleanup                  Cleanup alternatives and backups only
  all                      Run all steps (default)
EOF

  exit "$exit_code"
}

# Parse named arguments
while getopts ":hs-:" opt; do
  case ${opt} in
    h ) _usage 0 ;;
    s ) sudo_cmd="" ;;
    - )
      case "${OPTARG}" in
        help) _usage 0 ;;
        appimage-build)
          appimage_build=1
          skip_libva=1
          ;;
        cuda-patches)
          cuda_patches=1
          ;;
        cuda-runfile)
          force_cuda_runfile=1
          ;;
        cuda-system-package=*)
          cuda_system_package_name="${OPTARG#*=}"
          ;;
        num-processors=*)
          num_processors="${OPTARG#*=}"
          num_processors_set=1
          ;;
        publisher-name=*)
          publisher_name="${OPTARG#*=}"
          ;;
        publisher-website=*)
          publisher_website="${OPTARG#*=}"
          ;;
        publisher-issue-url=*)
          publisher_issue_url="${OPTARG#*=}"
          ;;
        skip-cleanup) skip_cleanup=1 ;;
        skip-cuda) skip_cuda=1 ;;
        skip-libva) skip_libva=1 ;;
        skip-package) skip_package=1 ;;
        sudo-off) sudo_cmd="" ;;
        ubuntu-test-repo) ubuntu_test_repo=1 ;;
        step=*)
          step="${OPTARG#*=}"
          ;;
        *)
          echo "Invalid option: --${OPTARG}" 1>&2
          _usage 1
          ;;
      esac
      ;;
    \? )
      echo "Invalid option: -${OPTARG}" 1>&2
      _usage 1
      ;;
  esac
done
shift $((OPTIND -1))

# dependencies array to build out
dependencies=()

function add_arch_deps() {
  # The PKGBUILD is the one list of what Zenith needs on Arch; read it rather than keep a copy
  # here that drifts. Its arrays are plain literals, so the unconfigured template works.
  local pkgbuild="${script_dir}/../packaging/linux/Arch/PKGBUILD"
  local use_cuda="false"
  if [[ "$skip_cuda" == 0 ]]; then
    use_cuda="true"
  fi

  local pkgbuild_deps=()
  mapfile -t pkgbuild_deps < <(
    _use_cuda="$use_cuda" CARCH="$architecture" bash -c \
      'source "$1" >/dev/null 2>&1; printf "%s\n" "${depends[@]}" "${makedepends[@]}"' \
      _ "$pkgbuild"
  )
  if [[ "${#pkgbuild_deps[@]}" == 0 ]]; then
    echo "Could not read the dependencies from $pkgbuild"
    return 1
  fi

  dependencies+=(
    'base-devel'  # makepkg and the toolchain
    'namcap'  # PKGBUILD and package linting in the package step
    'ninja'  # the generator for the development build (--skip-package)
    "${pkgbuild_deps[@]}"
  )
  return 0
}

function add_debian_based_deps() {
  dependencies+=(
    "appstream"
    "appstream-util"
    "bison"  # required if we need to compile doxygen
    "build-essential"
    "cmake"
    "desktop-file-utils"
    "${DOXYGEN}"
    "file"
    "flex"  # required if we need to compile doxygen
    "gcc-${gcc_version}"
    "g++-${gcc_version}"
    "git"
    "glslang-tools"  # Vulkan shader compiler
    "graphviz"
    "libcap-dev"  # KMS
    "libcurl4-openssl-dev"
    "libdrm-dev"  # KMS
    "libevdev-dev"
    "libgbm-dev"
    "libminiupnpc-dev"
    "libnotify-dev"
    "libnuma-dev"
    "libopus-dev"
    "libpipewire-0.3-dev"
    "libpulse-dev"
    "libssl-dev"
    "libsystemd-dev"
    "libudev-dev"
    "libwayland-dev"  # Wayland
    "libx11-dev"  # X11
    "libxcb-shm0-dev"  # X11
    "libxcb-xfixes0-dev"  # X11
    "libxcb1-dev"  # X11
    "libxfixes-dev"  # X11
    "libxrandr-dev"  # X11
    "libxtst-dev"  # X11
    "libvulkan-dev"  # Vulkan
    "ninja-build"
    "npm"  # web-ui
    "python3-jinja2"  # glad OpenGL/EGL loader generator
    "python3-setuptools"  # glad OpenGL/EGL loader generated, v2.0.0
    "qt6-base-dev"
    "systemd"
    "udev"
    "wget"  # necessary for cuda install with `run` file
    "xvfb"  # necessary for headless unit testing
  )

  # Ubuntu 22.04 uses a different package name for Qt6 SVG
  if [[ "$distro" == "ubuntu" ]] && [[ "$version" == "22.04" ]]; then
    dependencies+=(
      "libgl-dev"  # OpenGL development headers, needed for qt6-svg
      "libqt6svg6-dev"
    )
  else
    dependencies+=("qt6-svg-dev")
  fi

  if [[ "$skip_libva" == 0 ]]; then
    dependencies+=(
      "libva-dev"  # VA-API
    )
  fi
  return 0
}

function add_test_ppa() {
  if [[ "$ubuntu_test_repo" == 1 ]]; then
    $package_install_command "software-properties-common"
    ${sudo_cmd} add-apt-repository ppa:ubuntu-toolchain-r/test -y
  fi
  return 0
}

function add_debian_deps() {
  add_test_ppa
  add_debian_based_deps
  dependencies+=(
    "systemd-dev"
  )
  return 0
}

function add_ubuntu_deps() {
  # Enable universe; qt6-base-dev and several other required packages live there.
  $package_install_command "software-properties-common"
  ${sudo_cmd} add-apt-repository universe -y
  add_test_ppa
  add_debian_based_deps

  if [[ "$skip_cuda" == 0 ]] && [[ "$cuda_system_package" == 1 ]]; then
    if [[ -z "$cuda_system_package_name" ]]; then
      echo "CUDA system package was requested, but no package name was configured."
      return 1
    fi

    echo "Using CUDA system package: $cuda_system_package_name"
    dependencies+=(
      "$cuda_system_package_name"
    )
  fi

  if [[ "$(printf '%s\n' "$version" "24.04" | sort -V | head -n1)" == "24.04" ]]; then
    dependencies+=(
      "systemd-dev"
    )
  fi
  return 0
}

function add_fedora_deps() {
  dependencies+=(
    "appstream"
    "cmake"
    "desktop-file-utils"
    "${DOXYGEN}"
    "gcc${gcc_version}"
    "gcc${gcc_version}-c++"
    "git"
    "glslc"
    "graphviz"
    "libappstream-glib"
    "libcap-devel"
    "libcurl-devel"
    "libdrm-devel"
    "libevdev-devel"
    "libnotify-devel"
    "libX11-devel"  # X11
    "libxcb-devel"  # X11
    "libXcursor-devel"  # X11
    "libXfixes-devel"  # X11
    "libXi-devel"  # X11
    "libXinerama-devel"  # X11
    "libXrandr-devel"  # X11
    "libXtst-devel"  # X11
    "mesa-libGL-devel"
    "mesa-libgbm-devel"
    "miniupnpc-devel"
    "ninja-build"
    "npm"
    "numactl-devel"
    "openssl-devel"
    "opus-devel"
    "pipewire-devel"
    "pulseaudio-libs-devel"
    "python3-jinja2"  # glad OpenGL/EGL loader generator
    "python3-setuptools"  # glad OpenGL/EGL loader generated, v2.0.0
    "qt6-qtbase-devel"
    "qt6-qtsvg-devel"
    "rpm-build"  # if you want to build an RPM binary package
    "vulkan-loader-devel"
    "wget"  # necessary for cuda install with `run` file
    "which"  # necessary for cuda install with `run` file
    "xorg-x11-server-Xvfb"  # necessary for headless unit testing
  )

  if [[ "$skip_libva" == 0 ]]; then
    dependencies+=(
      "libva-devel"  # VA-API
    )
  fi
  return 0
}

function install_cuda() {
  setup_cuda_system_package_environment

  # Check if CUDA is already available
  if [[ "$force_cuda_runfile" == 1 ]] && [[ -f "${build_dir}/cuda/bin/nvcc" ]]; then
    apply_cuda_patches "${build_dir}/cuda"
    return
  elif [[ "$force_cuda_runfile" == 0 ]] && detect_nvcc_path > /dev/null 2>&1; then
    if [[ "$cuda_system_package" == 1 ]]; then
      apply_cuda_patches "$(cuda_system_toolkit_path)"
    fi
    return
  fi

  if [[ "$cuda_system_package" == 1 ]]; then
    echo "CUDA system package '$cuda_system_package_name' was requested, but nvcc was not found after dependency installation."
    return 1
  fi

  local cuda_override_arg=""
  if [[ "$distro" == "fedora" ]]; then
    cuda_override_arg="--override"
  fi

  local cuda_prefix="https://developer.download.nvidia.com/compute/cuda/"
  local cuda_suffix=""
  if [[ "$architecture" == "${AARCH64}" ]]; then
    local cuda_suffix="_sbsa"
  fi

  if [[ "$architecture" == "${AARCH64}" ]]; then
    # we need to patch the math-vector.h file for aarch64 fedora
    # back up /usr/include/bits/math-vector.h
    math_vector_file=""
    if [[ "$distro" == "ubuntu" ]] || [[ "$version" == "24.04" ]]; then
      math_vector_file="/usr/include/aarch64-linux-gnu/bits/math-vector.h"
    elif [[ "$distro" == "fedora" ]]; then
      math_vector_file="/usr/include/bits/math-vector.h"
    fi

    if [[ -n "$math_vector_file" ]]; then
      # patch headers https://bugs.launchpad.net/ubuntu/+source/mumax3/+bug/2032624
      ${sudo_cmd} cp "$math_vector_file" "$math_vector_file.bak"
      ${sudo_cmd} sed -i 's/__Float32x4_t/int/g' "$math_vector_file"
      ${sudo_cmd} sed -i 's/__Float64x2_t/int/g' "$math_vector_file"
      ${sudo_cmd} sed -i 's/__SVFloat32_t/float/g' "$math_vector_file"
      ${sudo_cmd} sed -i 's/__SVFloat64_t/float/g' "$math_vector_file"
      ${sudo_cmd} sed -i 's/__SVBool_t/int/g' "$math_vector_file"
    fi
  fi

  local url="${cuda_prefix}${cuda_version}/local_installers/cuda_${cuda_version}_${cuda_build}_linux${cuda_suffix}.run"
  echo "cuda url: ${url}"
  wget "$url" --progress=bar:force:noscroll -q --show-progress -O "${build_dir}/cuda.run"
  chmod a+x "${build_dir}/cuda.run"
  "${build_dir}/cuda.run" --silent --toolkit --toolkitpath="${build_dir}/cuda" --no-opengl-libs --no-man-page --no-drm "$cuda_override_arg"
  rm "${build_dir}/cuda.run"

  apply_cuda_patches "${build_dir}/cuda"
  return 0
}

function check_version() {
  local package_name=$1
  local min_version=$2
  local max_version=$3
  local installed_version

  echo "Checking if $package_name is installed and at least version $min_version"

  if [[ "$distro" == "debian" ]] || [[ "$distro" == "ubuntu" ]]; then
    installed_version=$(dpkg -s "$package_name" 2>/dev/null | grep '^Version:' | awk '{print $2}')
  elif [[ "$distro" == "fedora" ]]; then
    installed_version=$(rpm -q --queryformat '%{VERSION}' "$package_name" 2>/dev/null)
  elif [[ "$distro" == "arch" ]]; then
    installed_version=$(pacman -Q "$package_name" 2>/dev/null | awk '{print $2}')
  else
    echo "Unsupported Distro"
    return 1
  fi

  if [[ -z "$installed_version" ]]; then
    echo "Package not installed"
    return 1
  fi

if [[ "$(printf '%s\n' "$installed_version" "$min_version" | sort -V | head -n1)" = "$min_version" ]] && \
   [[ "$(printf '%s\n' "$installed_version" "$max_version" | sort -V | head -n1)" = "$installed_version" ]]; then
    echo "Installed version is within range"
    return 0
  else
    echo "$package_name version $installed_version is out of range"
    return 1
  fi
}

function run_step_deps() {
  echo "Running step: Install dependencies"

  # Update the package list
  $package_update_command

  if [[ "$distro" == "arch" ]]; then
    add_arch_deps
  elif [[ "$distro" == "debian" ]]; then
    add_debian_deps
  elif [[ "$distro" == "ubuntu" ]]; then
    add_ubuntu_deps
  elif [[ "$distro" == "fedora" ]]; then
    add_fedora_deps
    ${sudo_cmd} dnf group install "development-tools" -y
  fi

  # Install the dependencies
  $package_install_command "${dependencies[@]}"

  # reload the environment (absent in CI containers)
  if [[ -f ~/.bashrc ]]; then
    # shellcheck source=/dev/null
    source ~/.bashrc
  fi

  # Arch's cuda package puts nvcc on PATH only for new login shells (its profile.d script needs
  # /etc/profile's append_path, so it cannot be sourced alone); detect_nvcc_path looks in
  # /opt/cuda directly instead.
  set_compiler_env

  # compile cmake if the version is too low
  if ! check_version "cmake" "$cmake_min" "inf"; then
    cmake_prefix="https://github.com/Kitware/CMake/releases/download/v"
    if [[ "$architecture" == "x86_64" ]]; then
      cmake_arch="x86_64"
    elif [[ "$architecture" == "${AARCH64}" ]]; then
      cmake_arch="${AARCH64}"
    fi
    url="${cmake_prefix}${target_cmake_version}/cmake-${target_cmake_version}-linux-${cmake_arch}.sh"
    echo "cmake url: ${url}"
    wget "$url" --progress=bar:force:noscroll -q --show-progress -O "${build_dir}/cmake.sh"
    ${sudo_cmd} sh "${build_dir}/cmake.sh" --skip-license --prefix=/usr/local
    echo "cmake installed, version:"
    cmake --version
  fi

  # compile doxygen if version is too low
  if ! check_version "${DOXYGEN}" "$doxygen_min" "$doxygen_max"; then
    if [[ "${SUNSHINE_COMPILE_DOXYGEN}" == "true" ]]; then
      echo "Compiling doxygen"
      doxygen_url="https://github.com/doxygen/doxygen/releases/download/Release_${_doxygen_min}/${DOXYGEN}-${doxygen_min}.src.tar.gz"
      echo "${DOXYGEN} url: ${doxygen_url}"
      pushd "${build_dir}"
        wget "$doxygen_url" --progress=bar:force:noscroll -q --show-progress -O "${DOXYGEN}.tar.gz"
        tar -xzf "${DOXYGEN}.tar.gz"
        cd "${DOXYGEN}-${doxygen_min}"
        cmake -DCMAKE_BUILD_TYPE=Release -G="Ninja" -B="build" -S="."
        ninja -C "build" -j"${num_processors}"
        ${sudo_cmd} ninja -C "build" install
      popd
    else
      echo "${DOXYGEN} version not in range, skipping docs"
      # Note: cmake_args will be set in cmake step
    fi
  fi

  # install node from nvm
  if [[ "$nvm_node" == 1 ]]; then
    nvm_url="https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh"
    echo "nvm url: ${nvm_url}"
    wget -qO- ${nvm_url} | bash

    # shellcheck source=/dev/null  # we don't care that shellcheck cannot find nvm.sh
    source "$HOME/.nvm/nvm.sh"
    nvm install node
    nvm use node
  fi

  # run the cuda install (on Arch the cuda package was installed with the other dependencies)
  if [[ "$skip_cuda" == 0 ]] && [[ "$distro" != "arch" ]]; then
    install_cuda
  fi
  return 0
}

function run_step_cmake() {
  echo "Running step: CMake configure"

  # Setup NVM environment if needed (for web UI builds)
  setup_nvm_environment
  setup_cuda_system_package_environment
  if [[ "$skip_cuda" == 0 ]] && [[ "$cuda_system_package" == 1 ]]; then
    apply_cuda_patches "$(cuda_system_toolkit_path)"
  fi

  # Detect CUDA path using the reusable function
  nvcc_path=""
  if [[ "$skip_cuda" == 0 ]]; then
    if [[ "$force_cuda_runfile" == 1 ]] && [[ -f "${build_dir}/cuda/bin/nvcc" ]]; then
      nvcc_path="${build_dir}/cuda/bin/nvcc"
    else
      nvcc_path=$(detect_nvcc_path)
    fi
  fi

  set_compiler_env

  # prepare CMAKE args
  cmake_args=(
    "-B=build"
    "-G=Ninja"
    "-S=."
    "-DBUILD_WERROR=ON"
    "-DCMAKE_BUILD_TYPE=Release"
    "-DCMAKE_INSTALL_PREFIX=/usr"
    "-DSUNSHINE_ASSETS_DIR=share/zenith"
    "-DSUNSHINE_EXECUTABLE_PATH=/usr/bin/zenith"
    "-DSUNSHINE_ENABLE_DRM=ON"
    "-DSUNSHINE_ENABLE_KWIN=ON"
    "-DSUNSHINE_ENABLE_PORTAL=ON"
    "-DSUNSHINE_ENABLE_WAYLAND=ON"
    "-DSUNSHINE_ENABLE_X11=ON"
  )

  if [[ "$appimage_build" == 1 ]]; then
    cmake_args+=("-DSUNSHINE_BUILD_APPIMAGE=ON")
  fi

  # Publisher metadata. Each element is already one argument, so no inner quotes: they would
  # end up inside the cached values.
  publisher_cmake_args

  # Handle doxygen docs flag
  if ! check_version "${DOXYGEN}" "$doxygen_min" "$doxygen_max" && [[ "${SUNSHINE_COMPILE_DOXYGEN}" != "true" ]]; then
    cmake_args+=("-DBUILD_DOCS=OFF")
  fi

  # Handle CUDA
  if [[ "$skip_cuda" == 0 ]]; then
    cmake_args+=("-DSUNSHINE_ENABLE_CUDA=ON")
    if [[ -n "$nvcc_path" ]]; then
      cmake_args+=("-DCMAKE_CUDA_COMPILER:PATH=$nvcc_path")
      cmake_args+=("-DCMAKE_CUDA_HOST_COMPILER=$(cuda_host_compiler)")
    fi
  else
    cmake_args+=("-DSUNSHINE_ENABLE_CUDA=OFF")
  fi

  # Cmake stuff here
  mkdir -p "build"
  echo "cmake args:"
  echo "${cmake_args[@]}"
  cmake "${cmake_args[@]}"
  return 0
}

# Append the publisher metadata options to cmake_args.
function publisher_cmake_args() {
  if [[ -n "$publisher_name" ]]; then
    cmake_args+=("-DSUNSHINE_PUBLISHER_NAME=${publisher_name}")
  fi
  if [[ -n "$publisher_website" ]]; then
    cmake_args+=("-DSUNSHINE_PUBLISHER_WEBSITE=${publisher_website}")
  fi
  if [[ -n "$publisher_issue_url" ]]; then
    cmake_args+=("-DSUNSHINE_PUBLISHER_ISSUE_URL=${publisher_issue_url}")
  fi
  return 0
}

# Run a command in the environment an Arch package is meant to build in: the system's tools and
# libraries, not whatever comes first on the user's PATH. An active conda or virtualenv puts its
# own python3 there, which namcap (`/usr/bin/env python3 -m namcap`) and the build's Python
# steps would otherwise pick up and fail with. Arch's own builds use a clean chroot for this.
#
# Arguments: [VAR=value ...] command [args ...], as for env(1).
function arch_system_env() {
  env -u PYTHONHOME -u PYTHONPATH -u VIRTUAL_ENV \
    -u CONDA_PREFIX -u CONDA_DEFAULT_ENV -u CONDA_EXE -u CONDA_PYTHON_EXE -u CONDA_SHLVL \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/bin" "$@"
}

# Run a lint command (namcap) in the system environment. Lint findings are advice, so a failure
# here warns rather than stopping the package build.
function arch_lint() {
  if ! command -v "$1" > /dev/null; then
    return 0
  fi
  if ! arch_system_env "$@"; then
    echo "Warning: '$*' failed; continuing without it."
  fi
  return 0
}

# Build the Arch package: configure the PKGBUILD for this checkout, then let makepkg build,
# check and package it from the last commit. The package lands in build/cpack_artifacts, next
# to where the DEB and RPM go on other distros.
function run_step_package_arch() {
  local repo_dir
  repo_dir=$(readlink -f "${script_dir}/..")
  local pkg_dir="${build_dir}/archlinux"
  local artifacts_dir="${build_dir}/cpack_artifacts"
  # The package name, from the PKGBUILD itself (it is not 'zenith'; see the comment there).
  local arch_pkgname
  arch_pkgname=$(bash -c 'source "$1" >/dev/null 2>&1; echo "$pkgname"' _ \
    "${script_dir}/../packaging/linux/Arch/PKGBUILD")
  if [[ -z "$arch_pkgname" ]]; then
    echo "Could not read pkgname from packaging/linux/Arch/PKGBUILD"
    return 1
  fi

  if [[ -n "$(git -C "$repo_dir" status --porcelain --untracked-files=no --ignore-submodules)" ]]; then
    echo "Warning: the working tree has uncommitted changes. makepkg builds the last commit"
    echo "($(git -C "$repo_dir" rev-parse --short HEAD)), so they will not be in the package."
  fi

  local pkg_version
  if [[ -n "${BUILD_VERSION:-}" ]]; then
    # pkgver may not contain '-'. Dropping it follows Arch's form for pre-releases: a v1.0.0-rc1
    # tag becomes 1.0.0rc1, which pacman orders before 1.0.0.
    pkg_version="${BUILD_VERSION#v}"
    pkg_version="${pkg_version//-/}"
  else
    pkg_version=$(arch_package_version "$repo_dir")
  fi
  echo "Package version: ${pkg_version}"

  # A fresh configure every time: the PKGBUILD bakes in the commit and version.
  rm -rf "${pkg_dir}/configure"
  mkdir -p "${pkg_dir}" "${artifacts_dir}"
  cmake_args=(
    "-S=${repo_dir}"
    "-B=${pkg_dir}/configure"
    "-DSUNSHINE_CONFIGURE_ONLY=ON"
    "-DSUNSHINE_CONFIGURE_PKGBUILD=ON"
  )
  publisher_cmake_args
  BRANCH="$(git -C "$repo_dir" rev-parse --abbrev-ref HEAD)" \
    BUILD_VERSION="$pkg_version" \
    CLONE_URL="file://${repo_dir}" \
    COMMIT="$(git -C "$repo_dir" rev-parse HEAD)" \
    cmake "${cmake_args[@]}"
  cp "${pkg_dir}/configure/PKGBUILD" "${pkg_dir}/configure/${arch_pkgname}.install" "${pkg_dir}/"

  local use_cuda="false"
  if [[ "$skip_cuda" == 0 ]]; then
    use_cuda="true"
  fi

  local makepkg_env=(
    "_use_cuda=${use_cuda}"
    "_run_unit_tests=${_run_unit_tests:-false}"
    "_werror=${_werror:-false}"
    "PKGDEST=${artifacts_dir}"
  )
  # makepkg.conf owns the build parallelism, but stock Arch leaves MAKEFLAGS commented out, which
  # builds with a single job. Offer -j<nproc> from the environment: a MAKEFLAGS set in
  # makepkg.conf (CachyOS sets one) is applied after it and wins. --num-processors overrides both.
  if [[ "$num_processors_set" == 1 ]]; then
    makepkg_env+=("CMAKE_BUILD_PARALLEL_LEVEL=${num_processors}")
  elif [[ -z "${MAKEFLAGS:-}" ]]; then
    makepkg_env+=("MAKEFLAGS=-j${num_processors}")
  fi

  # makepkg keeps every package it has built in PKGDEST; drop the older ones so the install glob
  # in the docs (and a user's tab completion) finds exactly one.
  rm -f "${artifacts_dir}/${arch_pkgname}"-[0-9]*.pkg.tar.* "${artifacts_dir}/${arch_pkgname}"-debug-*.pkg.tar.*

  pushd "${pkg_dir}" > /dev/null
    arch_lint namcap -i PKGBUILD
    # --cleanbuild: never package objects left over from an older commit
    arch_system_env "${makepkg_env[@]}" makepkg --syncdeps --noconfirm --cleanbuild --force
  popd > /dev/null

  local pkg_file
  pkg_file=$(find "${artifacts_dir}" -maxdepth 1 -name "${arch_pkgname}-${pkg_version}-*.pkg.tar.*" \
    ! -name "*.sig" | head -n1)
  if [[ -z "$pkg_file" ]]; then
    echo "makepkg finished but no package was found in ${artifacts_dir}"
    return 1
  fi
  arch_lint namcap "$pkg_file"
  echo "Package: ${pkg_file}"
  echo "Install it with: sudo pacman -U ${pkg_file}"
  return 0
}

function run_step_validation() {
  echo "Running step: Validation"

  # Run appstream validation, etc.
  appstreamcli validate "build/io.github.jacksonpate.Zenith.metainfo.xml"
  # --nonet: minimal containers lack a TLS backend for appstream-util's screenshot
  # fetch; validate offline like Fedora packaging does.
  appstream-util --nonet validate "build/io.github.jacksonpate.Zenith.metainfo.xml"
  desktop-file-validate "build/io.github.jacksonpate.Zenith.desktop"
  if [[ "$appimage_build" == 0 ]]; then
    desktop-file-validate "build/io.github.jacksonpate.Zenith.terminal.desktop"
  fi
  return 0
}

function run_step_build() {
  echo "Running step: Build"

  # Setup NVM environment if needed (for web UI builds)
  setup_nvm_environment

  # Build the project
  ninja -C "build" -j"${num_processors}"
  return 0
}

function run_step_package() {
  echo "Running step: Package"

  # Create the package
  if [[ "$skip_package" == 0 ]]; then
    if [[ "$distro" == "arch" ]]; then
      run_step_package_arch
    elif [[ "$distro" == "debian" ]] || [[ "$distro" == "ubuntu" ]]; then
      cpack -G DEB --config ./build/CPackConfig.cmake
    elif [[ "$distro" == "fedora" ]]; then
      cpack -G RPM --config ./build/CPackConfig.cmake
    fi
  fi
  return 0
}

function run_step_cleanup() {
  echo "Running step: Cleanup"

  # restore the math-vector.h file
  if [[ "$skip_cleanup" == 0 ]] && [[ "$architecture" == "${AARCH64}" ]] && [[ -n "$math_vector_file" ]]; then
    ${sudo_cmd} mv -f "$math_vector_file.bak" "$math_vector_file"
  fi
  return 0
}

function run_install() {
  case "$step" in
    deps)
      run_step_deps
      ;;
    cmake)
      run_step_cmake
      ;;
    validation)
      run_step_validation
      ;;
    build)
      run_step_build
      ;;
    package)
      run_step_package
      ;;
    cleanup)
      run_step_cleanup
      ;;
    all)
      run_step_deps
      if [[ "$distro" == "arch" ]] && [[ "$skip_package" == 0 ]]; then
        # makepkg configures, validates, builds and checks on its own; a separate build first
        # would compile everything twice.
        run_step_package
      else
        run_step_cmake
        run_step_validation
        run_step_build
        run_step_package
      fi
      run_step_cleanup
      ;;
    *)
      echo "Invalid step: $step"
      echo "Valid steps are: deps, cmake, validation, build, package, cleanup, all"
      exit 1
      ;;
  esac
  return 0
}

# Determine the OS and call the appropriate function
cat /etc/os-release

# os-release fields, read in a subshell so its variables stay out of this script
os_id=$(. /etc/os-release && echo "${ID:-}")
os_id_like=$(. /etc/os-release && echo "${ID_LIKE:-}")

if [[ "$os_id" == "arch" ]] || [[ " ${os_id_like} " == *" arch "* ]]; then
  # Arch Linux and derivatives: CachyOS, EndeavourOS, Manjaro, Garuda, Arch Linux ARM, ...
  distro="arch"
  version=""
  package_update_command="${sudo_cmd} pacman -Syu --noconfirm"
  # -S without -y: the update command just synced and upgraded, so this is no partial upgrade
  package_install_command="${sudo_cmd} pacman -S --needed --noconfirm"
  nvm_node=0
  gcc_version=""  # the system gcc, as Arch packages use
elif grep -q "Debian GNU/Linux 12 (bookworm)" /etc/os-release; then
  distro="debian"
  version="12"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="13"
  nvm_node=0
elif grep -q "Debian GNU/Linux 13 (trixie)" /etc/os-release; then
  distro="debian"
  version="13"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=0
elif grep -q "PLATFORM_ID=\"platform:f42\"" /etc/os-release; then
  distro="fedora"
  version="42"
  package_update_command="${sudo_cmd} dnf update -y"
  package_install_command="${sudo_cmd} dnf install -y"
  gcc_version="14"
  nvm_node=0
elif grep -q '^ID=fedora$' /etc/os-release && grep -q '^VERSION_ID=43$' /etc/os-release; then
  distro="fedora"
  version="43"
  package_update_command="${sudo_cmd} dnf update -y"
  package_install_command="${sudo_cmd} dnf install -y"
  gcc_version="14"
  nvm_node=0
elif grep -q '^ID=fedora$' /etc/os-release && grep -q '^VERSION_ID=44$' /etc/os-release; then
  distro="fedora"
  version="44"
  package_update_command="${sudo_cmd} dnf update -y"
  package_install_command="${sudo_cmd} dnf install -y"
  # F44 default gcc is 16 (too new for nvcc) and ships no gcc14 compat package;
  # gcc15/gcc15-c++ exist and nvcc 13.1 accepts gcc 15.
  gcc_version="15"
  # glibc 2.42 declares rsqrt/rsqrtf with noexcept(true); CUDA 13's headers don't.
  cuda_patches=1
  nvm_node=0
elif grep -q '^ID=fedora$' /etc/os-release && grep -q '^VERSION_ID=45$' /etc/os-release; then
  distro="fedora"
  version="45"
  package_update_command="${sudo_cmd} dnf update -y"
  package_install_command="${sudo_cmd} dnf install -y"
  cuda_version="13.1.1"
  cuda_build="590.48.01"
  gcc_version="15"
  # glibc 2.42 declares rsqrt/rsqrtf with noexcept(true); CUDA 13's headers don't.
  cuda_patches=1
  nvm_node=0
elif grep -q "Ubuntu 22.04" /etc/os-release; then
  distro="ubuntu"
  version="22.04"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=1
elif grep -q "Ubuntu 24.04" /etc/os-release; then
  distro="ubuntu"
  version="24.04"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=1
elif grep -q "Ubuntu 25.04" /etc/os-release; then
  distro="ubuntu"
  version="25.04"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=0
elif grep -q "Ubuntu 25.10" /etc/os-release; then
  distro="ubuntu"
  version="25.10"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=0
elif grep -q 'VERSION_ID="26.04"' /etc/os-release; then
  distro="ubuntu"
  version="26.04"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  cuda_patches=1
  if [[ "$force_cuda_runfile" == 0 ]]; then
    cuda_system_package=1
    if [[ -z "$cuda_system_package_name" ]]; then
      cuda_system_package_name="cuda-toolkit-13-1"
    fi
  fi
  gcc_version="14"
  nvm_node=0
elif grep -q '^ID_LIKE=.*ubuntu' /etc/os-release && grep -q '^UBUNTU_CODENAME=noble' /etc/os-release; then
  # Ubuntu 24.04 derivatives, e.g. Linux Mint 22.x
  distro="ubuntu"
  version="24.04"
  package_update_command="${sudo_cmd} apt-get update"
  package_install_command="${sudo_cmd} apt-get install -y"
  gcc_version="14"
  nvm_node=1
else
  echo "Unsupported Distro or Version"
  exit 1
fi

architecture=$(uname -m)

if [[ "$distro" == "arch" ]]; then
  if [[ "$EUID" == 0 ]] && [[ "$skip_package" == 0 ]] && [[ "$step" =~ ^(all|package)$ ]]; then
    echo "makepkg refuses to run as root. Run this script as a normal user with sudo rights."
    exit 1
  fi
  if [[ "$force_cuda_runfile" == 1 ]]; then
    echo "--cuda-runfile is not supported on Arch-based distros; the cuda package is used instead."
    exit 1
  fi
  if [[ "$architecture" == "${AARCH64}" ]] && [[ "$skip_cuda" == 0 ]]; then
    echo "Arch Linux ARM does not package CUDA; building without it."
    skip_cuda=1
  fi
fi

echo "Detected Distro: $distro"
echo "Detected Version: $version"
echo "Detected Architecture: $architecture"

if [[ "$architecture" != "x86_64" ]] && [[ "$architecture" != "${AARCH64}" ]]; then
  echo "Unsupported Architecture"
  exit 1
fi

# export variables for github actions ci
if [[ -f "$GITHUB_ENV" ]]; then
  set_compiler_env
  {
    echo "CC=${CC}"
    echo "CXX=${CXX}"
    echo "GCC_VERSION=${gcc_version}"
  } >> "$GITHUB_ENV"
fi

# get directory of this script
script_dir="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
build_dir=$(readlink -f "$script_dir/../build")
echo "Script Directory: $script_dir"
echo "Build Directory: $build_dir"
mkdir -p "$build_dir"

run_install
