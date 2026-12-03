# PEFKit, over CResourceIO, which it imports, so whatever imports PEFKit does
# as well.
pefkit_add_c_module(CResourceIO INSTALL SOURCES CResourceIO/resource_io.c)
pefkit_add_library(PEFKit)
target_sources(PEFKit PRIVATE $<TARGET_OBJECTS:CResourceIO>)
target_include_directories(PEFKit PRIVATE
  $<TARGET_PROPERTY:CResourceIO,INTERFACE_INCLUDE_DIRECTORIES>)
target_link_libraries(PEFKit PUBLIC BinaryParsing)

# The PowerPC interpreter: the standard library only.
pefkit_add_library(PPC32Core)

# bluebox, with its C parts, which nothing else uses, compiled into it.
if(PEFKIT_BUILD_BLUEBOX)
  pefkit_add_c_module(CMORA SOURCES
    CMORA/mora_bridge.c
    CMORA/mora_import_stub.c
    CMORA/mora_trampoline.S
    CMORA/lowmem.c)
  pefkit_add_c_module(CMusashi SOURCES CMusashi/musashi_stub.c)
  target_compile_definitions(CMusashi PRIVATE MUSASHI_CNF="m68kconf.h")

  file(GLOB_RECURSE sources CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/Sources/BlueBox/*.swift)
  add_executable(bluebox
    ${sources}
    $<TARGET_OBJECTS:CMORA>
    $<TARGET_OBJECTS:CMusashi>)
  set_target_properties(bluebox PROPERTIES LINKER_LANGUAGE Swift)
  target_compile_options(bluebox PRIVATE -parse-as-library)
  target_include_directories(bluebox PRIVATE
    $<TARGET_PROPERTY:CMORA,INTERFACE_INCLUDE_DIRECTORIES>
    $<TARGET_PROPERTY:CMusashi,INTERFACE_INCLUDE_DIRECTORIES>
    $<TARGET_PROPERTY:CResourceIO,INTERFACE_INCLUDE_DIRECTORIES>)
  target_link_libraries(bluebox PRIVATE
    PEFKit
    PPC32Core
    Graphite
    GraphiteMemory
    GraphiteMixedMode
    GraphiteEvents
    ArgumentParser
    pthread)
  install(TARGETS bluebox RUNTIME DESTINATION bin)
endif()
