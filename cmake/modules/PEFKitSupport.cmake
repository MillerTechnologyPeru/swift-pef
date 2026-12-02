# Where swift-pef installs, and how its targets are added.

# The Swift resource directory's name for the system: `linux`.
if(NOT SWIFT_SYSTEM_NAME)
  string(TOLOWER "${CMAKE_SYSTEM_NAME}" SWIFT_SYSTEM_NAME)
endif()

# The directory of the resource directory that holds modules for the
# target's architecture. When cross compiling, set this (or
# CMAKE_SYSTEM_PROCESSOR) to the target's.
if(NOT SWIFT_SYSTEM_ARCH)
  set(SWIFT_SYSTEM_ARCH "${CMAKE_SYSTEM_PROCESSOR}")
endif()

set(PEFKIT_INSTALL_LIBDIR "lib/swift/${SWIFT_SYSTEM_NAME}" CACHE STRING
  "Where libraries install, under the prefix")
set(PEFKIT_INSTALL_SWIFTMODULEDIR "${PEFKIT_INSTALL_LIBDIR}/${SWIFT_SYSTEM_ARCH}" CACHE STRING
  "Where Swift modules install, under the prefix")
set(PEFKIT_INSTALL_CMODULEDIR "lib/swift" CACHE STRING
  "Where C modules install, each in a directory of its name, under the prefix")

# Adds a C target, compiled into whatever links it, with the module map
# SwiftPM generates for its public headers written here instead: one in the
# build directory naming the headers where they are, and, with INSTALL, one
# installed beside them in the resource directory, for the modules built over
# it without library evolution.
#
#   pefkit_add_c_module(<name> [INSTALL] SOURCES <source>...)
function(pefkit_add_c_module name)
  cmake_parse_arguments(PARSE_ARGV 1 ARG "INSTALL" "" "SOURCES")
  set(include ${PROJECT_SOURCE_DIR}/Sources/${name}/include)
  file(GLOB headers RELATIVE ${include} CONFIGURE_DEPENDS ${include}/*.h)

  set(map "module ${name} {\n")
  set(installed_map "module ${name} {\n")
  foreach(header IN LISTS headers)
    string(APPEND map "  header \"${include}/${header}\"\n")
    string(APPEND installed_map "  header \"${header}\"\n")
  endforeach()
  string(APPEND map "  export *\n}\n")
  string(APPEND installed_map "  export *\n}\n")
  file(WRITE ${CMAKE_BINARY_DIR}/modules/${name}/module.modulemap "${map}")

  add_library(${name} OBJECT ${ARG_SOURCES})
  target_include_directories(${name} PUBLIC
    ${include}
    ${CMAKE_BINARY_DIR}/modules/${name})

  if(ARG_INSTALL)
    file(WRITE ${CMAKE_BINARY_DIR}/installed-modules/${name}/module.modulemap "${installed_map}")
    list(TRANSFORM headers PREPEND ${include}/)
    install(FILES ${headers} ${CMAKE_BINARY_DIR}/installed-modules/${name}/module.modulemap
      DESTINATION ${PEFKIT_INSTALL_CMODULEDIR}/${name})
  endif()
endfunction()

# Adds one of swift-pef's Swift libraries, named for its module, from the
# Swift sources in Sources/<name>.
#
#   pefkit_add_library(<name>)
function(pefkit_add_library name)
  file(GLOB_RECURSE sources CONFIGURE_DEPENDS
    ${PROJECT_SOURCE_DIR}/Sources/${name}/*.swift)
  add_library(${name} ${sources})

  set_target_properties(${name} PROPERTIES
    INTERFACE_INCLUDE_DIRECTORIES ${CMAKE_Swift_MODULE_DIRECTORY})

  install(TARGETS ${name}
    ARCHIVE DESTINATION ${PEFKIT_INSTALL_LIBDIR}
    LIBRARY DESTINATION ${PEFKIT_INSTALL_LIBDIR}
    RUNTIME DESTINATION bin)
  install(FILES
      ${CMAKE_Swift_MODULE_DIRECTORY}/${name}.swiftmodule
      ${CMAKE_Swift_MODULE_DIRECTORY}/${name}.swiftdoc
    DESTINATION ${PEFKIT_INSTALL_SWIFTMODULEDIR}
    OPTIONAL)
endfunction()
