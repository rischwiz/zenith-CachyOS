#
# PATCH_COMMAND script for the fetched Boost sources: make Boost.Locale configure under CMake 4.5+.
#
# Boost.Locale up to 1.92 globs include/*.hpp and passes the result, including
# include/boost/locale.hpp, to source_group(TREE include/boost/locale). Older CMake compared the
# tree root as a plain string prefix, so "include/boost/locale.hpp" slipped through; CMake 4.5
# compares path components and stops with "is not a prefix of file". Boost fixed this upstream
# (boostorg/locale master: remove locale.hpp from the list before grouping); this applies the
# same change to the downloaded release. It is a no-op once a Boost release carries the fix.
#
# Usage: cmake -DBOOST_SOURCE_DIR=<dir> -P patch_boost_locale.cmake
#
if(NOT BOOST_SOURCE_DIR)
    message(FATAL_ERROR "patch_boost_locale.cmake: BOOST_SOURCE_DIR is not set")
endif()

set(_locale_cmake "${BOOST_SOURCE_DIR}/libs/locale/CMakeLists.txt")
if(NOT EXISTS "${_locale_cmake}")
    return()  # Boost.Locale not part of this source tree
endif()

file(READ "${_locale_cmake}" _contents)
set(_fix [[list(REMOVE_ITEM sources_inc "${CMAKE_CURRENT_SOURCE_DIR}/include/boost/locale.hpp")]])
string(FIND "${_contents}" "${_fix}" _already_fixed)
if(NOT _already_fixed EQUAL -1)
    return()  # upstream fix present, or this script already ran
endif()

set(_anchor [[list(FILTER sources_inc EXCLUDE REGEX "^src/")]])
string(FIND "${_contents}" "${_anchor}" _anchor_at)
if(_anchor_at EQUAL -1)
    message(WARNING "patch_boost_locale.cmake: Boost.Locale layout changed; not patched. "
            "Configuring with CMake 4.5+ may fail in source_group().")
    return()
endif()

string(REPLACE "${_anchor}" "${_anchor}\n${_fix}" _contents "${_contents}")
file(WRITE "${_locale_cmake}" "${_contents}")
message(STATUS "Patched Boost.Locale source_group() for CMake 4.5+")
