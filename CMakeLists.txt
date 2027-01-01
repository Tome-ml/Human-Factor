cmake_minimum_required(VERSION 3.24)
project(HumanFactor VERSION 0.3.0
  DESCRIPTION "Human Factor single-player AI overhaul for Ready or Not"
  HOMEPAGE_URL "https://github.com/Tome-ml/Human-Factor"
  LANGUAGES C CXX)

include(CTest)
option(HF_RESEARCH_APPROVED "Enable reviewed production research transport" OFF)
option(HF_DEVELOPMENT "Include inspector and input bindings" OFF)
if(WIN32)
  if(NOT MSVC OR MSVC_VERSION LESS 1943 OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
    message(FATAL_ERROR "UE4SS requires Windows x64 and MSVC 19.43 or newer")
  endif()
  if(CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_CONFIGURATION_TYPES Release CACHE STRING "" FORCE)
    set(CMAKE_CONFIGURATION_TYPES Release)
  elseif(NOT CMAKE_BUILD_TYPE STREQUAL "Release")
    message(FATAL_ERROR "Compile with the UE4SS Release CRT")
  endif()
endif()

set(HF_CACHE "${CMAKE_BINARY_DIR}/downloads" CACHE PATH "Digest-checked dependency cache")
set(HF_WORK "${CMAKE_BINARY_DIR}" CACHE PATH "Shared Human Factor build inputs")
set(deps "${HF_WORK}/dependencies")
set(generated "${HF_WORK}/generated")
file(MAKE_DIRECTORY "${generated}")
set(tooling "${CMAKE_CURRENT_SOURCE_DIR}/tools/human_factor/build")
find_package(Semblance 0.11.0 EXACT CONFIG REQUIRED)
set(semblance_stamp "${Semblance_DIR}/HumanFactor.sha256")
set(semblance_digest "")
if(EXISTS "${semblance_stamp}")
  file(READ "${semblance_stamp}" semblance_digest)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${semblance_stamp}")
endif()
set(HF_SEMBLANCE_SHA256 "${semblance_digest}" CACHE INTERNAL "Installed SDK input digest")
find_package(Python3 3.12 REQUIRED COMPONENTS Interpreter)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
  "${tooling}/acquire.py" "${tooling}/pe.py")
execute_process(
  COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.acquire "${deps}"
          --runtime-cache "${HF_CACHE}"
  COMMAND_ERROR_IS_FATAL ANY)
set(first "${deps}/sdk/deps/first")
if(WIN32)
  include("${deps}/sdk/cmake/modules/IDEVisibility.cmake")
  add_subdirectory("${first}/LuaRaw" lua)
  set(lua "${first}/LuaRaw/src")
else()
  # UE4SS Lua requires Windows locks
  set(lua "${deps}/lua-5.4.7/src")
  file(GLOB vm "${lua}/*.c")
  list(REMOVE_ITEM vm "${lua}/lua.c" "${lua}/luac.c")
  add_library(LuaRaw STATIC ${vm})
  target_compile_definitions(LuaRaw PRIVATE LUA_USE_POSIX)
  target_include_directories(LuaRaw PUBLIC "${lua}")
  target_link_libraries(LuaRaw PUBLIC m)
endif()
add_executable(hf_interpreter "${lua}/lua.c")
target_link_libraries(hf_interpreter PRIVATE LuaRaw)
set(output "${CMAKE_BINARY_DIR}/mod")
configure_file(mod/enabled.txt "${output}/enabled.txt" COPYONLY)
configure_file(LICENSE "${output}/LICENSE" COPYONLY)
set(semblance_license "${Semblance_DIR}/LICENSE")
if(NOT EXISTS "${semblance_license}")
  # Some SDK layouts put the license at the install root
  set(semblance_license "${Semblance_DIR}/../../../LICENSE")
endif()
set(dev "$<BOOL:${HF_DEVELOPMENT}>")
add_custom_target(bindings
  COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.notices
    "${HF_CACHE}" "${semblance_license}" "${output}/NOTICE"
  COMMAND "${CMAKE_COMMAND}" -E rm -f "${output}/Runtime-NOTICE" "${output}/Semblance-LICENSE"
  COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.bundle
    $<TARGET_FILE:hf_interpreter> "${deps}" "${output}/Scripts/main.lua" "${dev}"
  BYPRODUCTS "${output}/Scripts/main.lua" "${output}/NOTICE"
  VERBATIM)
add_custom_target(profiles
  COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.tables "${generated}/tables.hpp"
  BYPRODUCTS "${generated}/tables.hpp" VERBATIM)

set(model
  src/settings.cpp
  src/metrics.cpp
  src/npc/character.cpp
  src/npc/behavior.cpp
  src/runtime.cpp)
add_library(hf_core STATIC ${model}
  src/swat/coordination.cpp
  src/swat/navigation.cpp
  src/swat/exploration.cpp)
add_dependencies(hf_core profiles)
target_link_libraries(hf_core PUBLIC Semblance::semblance)
if(WIN32)
  target_link_libraries(hf_core PUBLIC bcrypt crypt32 winhttp)
endif()
target_compile_features(hf_core PUBLIC cxx_std_23)
target_include_directories(hf_core PUBLIC src "${deps}" PRIVATE "${generated}")
target_compile_definitions(hf_core PUBLIC NOMINMAX WIN32_LEAN_AND_MEAN $<${dev}:HF_DEVELOPMENT>
  HF_VERSION="${PROJECT_VERSION}" HF_SEMBLANCE_VERSION="${Semblance_VERSION}")
# Keep navigation edits from rebuilding JSON headers
set_target_properties(hf_core PROPERTIES UNITY_BUILD ON UNITY_BUILD_MODE GROUP)
set_source_files_properties(${model} PROPERTIES UNITY_GROUP model)
if(MSVC)
  target_compile_options(hf_core PUBLIC /fp:precise /EHsc /utf-8 /bigobj)
else()
  target_compile_options(hf_core PRIVATE -ffp-contract=off)
endif()

if(WIN32)
  set(implib "${CMAKE_BINARY_DIR}/UE4SS.lib")
  add_custom_command(OUTPUT "${implib}"
    COMMAND "${CMAKE_AR}" /nologo /machine:x64 "/def:${deps}/ue4ss.def" "/out:${implib}"
    DEPENDS "${deps}/ue4ss.def" VERBATIM)
  add_custom_target(ue4ss_import DEPENDS "${implib}")
  add_library(human_factor MODULE src/mod.cpp)
  add_dependencies(human_factor ue4ss_import)
  target_link_libraries(human_factor PRIVATE "${implib}")
  target_link_options(human_factor PRIVATE /Brepro /INCREMENTAL:NO)
  set_property(TARGET human_factor APPEND PROPERTY LINK_DEPENDS "${implib}")
  set_target_properties(human_factor PROPERTIES PREFIX "" OUTPUT_NAME main
    LIBRARY_OUTPUT_DIRECTORY "${output}/dlls/$<0:>" RUNTIME_OUTPUT_DIRECTORY "${output}/dlls/$<0:>")
  add_custom_command(TARGET human_factor POST_BUILD
    COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.pe
      $<TARGET_FILE:human_factor> "${deps}/ue4ss/UE4SS.dll" "${dev}"
    VERBATIM)
else()
  add_library(human_factor OBJECT src/mod.cpp)
endif()
target_sources(human_factor PRIVATE src/research.cpp src/transport.cpp)
if(WIN32 AND HF_RESEARCH_APPROVED AND NOT HF_DEVELOPMENT)
  target_compile_definitions(human_factor PRIVATE HF_RESEARCH_APPROVED)
endif()
target_link_libraries(human_factor PRIVATE hf_core)
# The generated GUITab header takes precedence
target_include_directories(human_factor PRIVATE
  "${deps}" "${deps}/sdk/UE4SS/include" "${deps}/fmt-11.2.0/include")
foreach(header File Input String LuaMadeSimple LuaRaw)
  target_include_directories(human_factor PRIVATE "${first}/${header}/include")
endforeach()

add_dependencies(human_factor bindings)

if(BUILD_TESTING)
  set(tests "${CMAKE_CURRENT_SOURCE_DIR}/tests")
  if(WIN32)
    add_executable(hf_study tests/native/study.cpp src/research.cpp src/transport.cpp)
    target_link_libraries(hf_study PRIVATE hf_core)
    target_compile_definitions(hf_study PRIVATE HF_RESEARCH_APPROVED)
    add_test(NAME study COMMAND hf_study)
  endif()
  add_executable(hf_lua tests/native/binding.cpp)
  target_link_libraries(hf_lua PRIVATE hf_core LuaRaw)
  add_executable(hf_replay tests/native/replay.cpp)
  target_link_libraries(hf_replay PRIVATE hf_core)
  # Keep the reference independent of the optional Semblance native wheel
  set(parity "${CMAKE_COMMAND}" -E env SEMBLANCE_BACKEND=python
    "${Python3_EXECUTABLE}" "${tests}/python/test_parity.py" $<TARGET_FILE:hf_replay>)
  add_test(NAME decisions COMMAND ${parity})
  if(HF_DEVELOPMENT)
    add_test(NAME diagnostics COMMAND ${parity} --diagnostics)
  endif()
  foreach(suite runtime assistance menu)
    add_test(NAME ${suite} COMMAND hf_interpreter -E "${tests}/lua/${suite}.lua")
  endforeach()
  add_test(NAME callbacks COMMAND hf_lua
           "${tests}/lua/load.lua" "${output}/Scripts/main.lua" "${dev}"
           "${tests}/lua/assistance.lua")
  add_test(NAME packaging COMMAND "${Python3_EXECUTABLE}" -m human_factor.build.release
           --check "${CMAKE_BINARY_DIR}")
endif()
