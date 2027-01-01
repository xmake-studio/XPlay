# Replaces media_kit's libmpv with a full build.
#
# `media_kit_libs_windows_audio` ships an ffmpeg configured with
# `--disable-filters --enable-filter=overlay --enable-filter=equalizer`, and an
# mpv without librubberband. Two things XPlay needs are missing from it:
#
#  * a good time stretcher. The best that build can do is `scaletempo2`, and
#    WSOLA warbles audibly on dense music even at 0.85x. `rubberband` does not
#    warble, and it shifts pitch in the same pass instead of needing a
#    resampling stage bolted on beside it.
#  * anything that can delay a sample. A reverb is delays; without `adelay`,
#    `asplit` and `amix` there is no way to write one.
#
# So the bundle takes libmpv from the mpv-winbuild-cmake release instead, which
# is the same libmpv the official Windows mpv ships. It costs about 100 MB in
# the installed bundle, which is the price of both features.
#
# Android keeps media_kit's build: no equivalent exists to drop in, and the app
# probes at runtime for what the backend can actually do (see DspFilters).

set(LIBMPV_FULL_ARCHIVE_NAME "mpv-dev-x86_64-20260811-git-f4d13e1c2c.7z")
set(LIBMPV_FULL_MD5 "259da949e538b29cb42b273123e82e82")
# From this repository's own branch: mpv-winbuild-cmake deletes its releases
# after a couple of months, and a build pinned to one then stops working on any
# machine that has not built before. To move to a newer libmpv, add its archive
# to that branch first.
set(LIBMPV_FULL_URL
  "https://raw.githubusercontent.com/xmake-studio/XPlay/build-deps/${LIBMPV_FULL_ARCHIVE_NAME}")

set(LIBMPV_FULL_ARCHIVE "${CMAKE_BINARY_DIR}/${LIBMPV_FULL_ARCHIVE_NAME}")
set(LIBMPV_FULL_DIR "${CMAKE_BINARY_DIR}/libmpv-full")
set(LIBMPV_FULL_DLL "${LIBMPV_FULL_DIR}/libmpv-2.dll")

# A half-written download from an interrupted build must not be trusted, and a
# tampered one even less, so the hash is checked before the file is used and
# the file is thrown away if it does not match.
if(EXISTS "${LIBMPV_FULL_ARCHIVE}")
  file(MD5 "${LIBMPV_FULL_ARCHIVE}" LIBMPV_FULL_ACTUAL_MD5)
  if(NOT LIBMPV_FULL_MD5 STREQUAL LIBMPV_FULL_ACTUAL_MD5)
    message(STATUS "libmpv: cached archive has the wrong hash, discarding it.")
    file(REMOVE "${LIBMPV_FULL_ARCHIVE}")
    file(REMOVE_RECURSE "${LIBMPV_FULL_DIR}")
  endif()
endif()

if(NOT EXISTS "${LIBMPV_FULL_ARCHIVE}")
  message(STATUS "libmpv: downloading ${LIBMPV_FULL_ARCHIVE_NAME} (31 MB)...")
  file(DOWNLOAD "${LIBMPV_FULL_URL}" "${LIBMPV_FULL_ARCHIVE}" SHOW_PROGRESS)
  file(MD5 "${LIBMPV_FULL_ARCHIVE}" LIBMPV_FULL_ACTUAL_MD5)
  if(NOT LIBMPV_FULL_MD5 STREQUAL LIBMPV_FULL_ACTUAL_MD5)
    file(REMOVE "${LIBMPV_FULL_ARCHIVE}")
    message(FATAL_ERROR
      "libmpv: ${LIBMPV_FULL_ARCHIVE_NAME} failed its integrity check. "
      "The download was removed; build again to retry.")
  endif()
endif()

if(NOT EXISTS "${LIBMPV_FULL_DLL}")
  message(STATUS "libmpv: extracting ${LIBMPV_FULL_ARCHIVE_NAME}...")
  file(MAKE_DIRECTORY "${LIBMPV_FULL_DIR}")
  # CMake's tar reads 7z through libarchive; this is the same call media_kit
  # makes for its own archive.
  execute_process(
    COMMAND "${CMAKE_COMMAND}" -E tar xzf "${LIBMPV_FULL_ARCHIVE}"
    WORKING_DIRECTORY "${LIBMPV_FULL_DIR}"
    RESULT_VARIABLE LIBMPV_FULL_EXTRACT_RESULT
  )
  if(NOT LIBMPV_FULL_EXTRACT_RESULT EQUAL 0 OR NOT EXISTS "${LIBMPV_FULL_DLL}")
    message(FATAL_ERROR "libmpv: could not extract ${LIBMPV_FULL_ARCHIVE_NAME}.")
  endif()
endif()

# Drop media_kit's copy rather than letting install order decide which of the
# two lands last: two files with the same name racing into the same directory
# is not something to leave to chance.
set(LIBMPV_FULL_FILTERED "")
foreach(LIBRARY ${PLUGIN_BUNDLED_LIBRARIES})
  get_filename_component(LIBMPV_FULL_LIBRARY_NAME "${LIBRARY}" NAME)
  if(NOT LIBMPV_FULL_LIBRARY_NAME STREQUAL "libmpv-2.dll")
    list(APPEND LIBMPV_FULL_FILTERED "${LIBRARY}")
  endif()
endforeach()
set(PLUGIN_BUNDLED_LIBRARIES ${LIBMPV_FULL_FILTERED})

install(FILES "${LIBMPV_FULL_DLL}"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)
