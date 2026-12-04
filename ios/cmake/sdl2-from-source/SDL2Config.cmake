# iOS: SDL2 is built from source by ios/CMakeLists.txt (add_subdirectory).
# The toolkit's find_package(SDL2 REQUIRED) finds this file, which only hands
# it the static library as SDL2::SDL2.
set(SDL2_FOUND TRUE)
if(NOT TARGET SDL2::SDL2)
    add_library(SDL2::SDL2 INTERFACE IMPORTED GLOBAL)
    set_target_properties(SDL2::SDL2 PROPERTIES INTERFACE_LINK_LIBRARIES SDL2-static)
endif()
