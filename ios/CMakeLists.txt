# Halo 2 recomp for iPad (phase 3a: CPU rendering through the toolkit's SDL window).
#
# One project, two hosts:
#   macOS arm64  link check: the same program as a command-line binary
#     cmake -S ios -B build-mac -G Ninja -DSSE2NEON_DIR=<dir>
#   iOS arm64    the iPad app (Halo2Recomp.app), SDL2 built from source
#     cmake -S ios -B build-ios -G Ninja -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64
#           -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DSSE2NEON_DIR=<dir> -DSDL2_SOURCE_DIR=<SDL2 source>
cmake_minimum_required(VERSION 3.20)
project(halo2_ios C OBJC)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

set(H2_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../halo2-native-tu15")
set(XBOXRECOMP_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../xboxrecomp-toolkit")
set(SSE2NEON_DIR "" CACHE PATH "Folder holding sse2neon.h")
set(H2_PORT_BUILD_ID "local" CACHE STRING "Build id written to the log")
if(NOT EXISTS "${SSE2NEON_DIR}/sse2neon.h")
    message(FATAL_ERROR "SSE2NEON_DIR must name a folder with sse2neon.h")
endif()

# ── SDL2: Homebrew's on macOS, built from source for iOS ──
if(IOS)
    set(SDL2_SOURCE_DIR "" CACHE PATH "SDL2 source tree (release-2.x)")
    if(NOT EXISTS "${SDL2_SOURCE_DIR}/CMakeLists.txt")
        message(FATAL_ERROR "SDL2_SOURCE_DIR must name an SDL2 source tree")
    endif()
    set(SDL_SHARED OFF CACHE BOOL "" FORCE)
    set(SDL_STATIC ON CACHE BOOL "" FORCE)
    set(SDL_TEST OFF CACHE BOOL "" FORCE)
    add_subdirectory(${SDL2_SOURCE_DIR} ${CMAKE_BINARY_DIR}/SDL2 EXCLUDE_FROM_ALL)
    set(SDL2_DIR "${CMAKE_CURRENT_SOURCE_DIR}/cmake/sdl2-from-source" CACHE PATH "" FORCE)
endif()

# ── toolkit: POSIX path, no D3D8/OpenGL layer (Halo 2 drives the NV2A directly) ──
set(XBOXRECOMP_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(XBOXRECOMP_BUILD_D3D8 OFF CACHE BOOL "" FORCE)
add_subdirectory(${XBOXRECOMP_DIR} ${CMAKE_BINARY_DIR}/xboxrecomp)

file(GLOB H2_GEN CONFIGURE_DEPENDS "${H2_DIR}/src/recomp/gen/*.c")
file(GLOB H2_DL_GEN CONFIGURE_DEPENDS "${H2_DIR}/src/downloader/gen/*.c")

set(H2_INCLUDES
    ${SSE2NEON_DIR}
    ${H2_DIR}/src
    ${H2_DIR}/installer
    ${H2_DIR}/src/recomp
    ${XBOXRECOMP_DIR}/include
    ${XBOXRECOMP_DIR}/include/xbox
    ${XBOXRECOMP_DIR}/src
    ${XBOXRECOMP_DIR}/src/kernel
    ${XBOXRECOMP_DIR}/src/apu
    # xboxrecomp.h's other headers (d3d8_xbox.h is types only: no D3D8 layer is built)
    ${XBOXRECOMP_DIR}/src/d3d
    ${XBOXRECOMP_DIR}/src/audio
    ${XBOXRECOMP_DIR}/src/input
    ${XBOXRECOMP_DIR}/src/nv2a)

set(H2_PORT_SOURCES
    src/ios_main.c
    src/h2_port_hooks.c
    src/touch_controls.c
    src/metal_backend.m
    src/launcher.m
    src/game_menu.m
    ${H2_DIR}/src/recomp_manual.c
    ${H2_DIR}/src/h2_switch_cases.c
    ${H2_DIR}/src/h2_xpp_extra.c
    ${H2_GEN})

if(IOS)
    add_executable(halo2_port MACOSX_BUNDLE ${H2_PORT_SOURCES})
    set_target_properties(halo2_port PROPERTIES
        OUTPUT_NAME Halo2Recomp
        MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in
        MACOSX_BUNDLE_GUI_IDENTIFIER com.halo2recomp.ipad
        MACOSX_BUNDLE_BUNDLE_VERSION 1
        MACOSX_BUNDLE_SHORT_VERSION_STRING 0.4.0
        XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
    target_link_libraries(halo2_port PRIVATE SDL2main SDL2-static
        "-framework UIKit" "-framework Foundation" "-framework CoreGraphics"
        "-framework QuartzCore" "-framework AVFoundation" "-framework AudioToolbox"
        "-framework CoreAudio" "-framework CoreMotion" "-framework GameController"
        "-framework Metal" "-weak_framework MetalFX" "-framework OpenGLES" "-framework CoreHaptics" "-framework CoreBluetooth")
    # App icon (Info.plist CFBundleIcons) and the start screen's picture, at
    # the top of the (flat) iOS bundle.
    set(H2_PORT_RES
        ${CMAKE_CURRENT_SOURCE_DIR}/res/AppIcon60x60@2x.png
        ${CMAKE_CURRENT_SOURCE_DIR}/res/AppIcon76x76@2x.png
        ${CMAKE_CURRENT_SOURCE_DIR}/res/AppIcon83.5x83.5@2x.png
        ${CMAKE_CURRENT_SOURCE_DIR}/res/LauncherIcon.png)
    add_custom_command(TARGET halo2_port POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different ${H2_PORT_RES} $<TARGET_BUNDLE_DIR:halo2_port>/
        VERBATIM)
else()
    add_executable(halo2_port ${H2_PORT_SOURCES})
    find_package(SDL2 REQUIRED)
    target_link_libraries(halo2_port PRIVATE SDL2::SDL2 "-framework Metal" "-framework Foundation")
endif()

target_include_directories(halo2_port PRIVATE ${H2_INCLUDES})
target_compile_definitions(halo2_port PRIVATE H2_PORT_BUILD_ID="${H2_PORT_BUILD_ID}")
target_link_libraries(halo2_port PRIVATE xboxrecomp)
# Lifted code only: the SSE->NEON shim, and warnings off so errors stand out.
set_source_files_properties(${H2_GEN} PROPERTIES
    COMPILE_OPTIONS "-include;${CMAKE_CURRENT_SOURCE_DIR}/x86_shim.h;-w")
target_compile_options(halo2_port PRIVATE -ferror-limit=50)

# The content downloader's lifted code: compile check only (its program comes later).
add_library(h2_downloader_check OBJECT ${H2_DL_GEN})
target_include_directories(h2_downloader_check PRIVATE ${H2_INCLUDES})
target_compile_options(h2_downloader_check PRIVATE
    -include ${CMAKE_CURRENT_SOURCE_DIR}/x86_shim.h -w -ferror-limit=50)
target_link_libraries(h2_downloader_check PRIVATE xboxrecomp)

# The Metal renderer: Objective-C, manual reference counting.
set_source_files_properties(src/metal_backend.m PROPERTIES COMPILE_OPTIONS "-fno-objc-arc")
