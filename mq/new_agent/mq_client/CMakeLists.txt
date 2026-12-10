cmake_minimum_required(VERSION 2.8.12)
project(kafka_agent_consumer CXX)

set(CMAKE_CXX_STANDARD 14)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(PLATFORM_SOURCES)
set(PLATFORM_LIBS)

if(WIN32)
  list(APPEND PLATFORM_SOURCES platform_windows.cpp)
  list(APPEND PLATFORM_LIBS urlmon advapi32 rpcrt4 winhttp)
else()
  list(APPEND PLATFORM_SOURCES platform_linux.cpp)
  list(APPEND PLATFORM_LIBS pthread)
endif()

add_executable(agent_consumer consumer.cpp ${PLATFORM_SOURCES})

if(MSVC)
  target_compile_options(agent_consumer PRIVATE /W4)
else()
  target_compile_options(agent_consumer PRIVATE -Wall -Wextra -Wpedantic)
endif()
include_directories("${CMAKE_SOURCE_DIR}/third_party")

# Optional: set RDKAFKA_ROOT to a custom install prefix, e.g.
#   -DRDKAFKA_ROOT=/opt/librdkafka-2.4.0
if(DEFINED RDKAFKA_INCLUDE_DIR)
  include_directories("${RDKAFKA_INCLUDE_DIR}")
elseif(DEFINED RDKAFKA_ROOT)
  file(GLOB_RECURSE RDKAFKA_HEADER_CANDIDATES "${RDKAFKA_ROOT}/rdkafka.h")
  set(RDKAFKA_INCLUDE_DIR "")
  foreach(candidate ${RDKAFKA_HEADER_CANDIDATES})
    get_filename_component(candidate_dir "${candidate}" DIRECTORY)
    get_filename_component(candidate_include_dir "${candidate_dir}/.." ABSOLUTE)
    if(EXISTS "${candidate_include_dir}/librdkafka/rdkafka.h")
      set(RDKAFKA_INCLUDE_DIR "${candidate_include_dir}")
      break()
    endif()
  endforeach()
  if(RDKAFKA_INCLUDE_DIR)
    include_directories("${RDKAFKA_INCLUDE_DIR}")
  endif()
endif()

if(DEFINED RDKAFKA_LIB)
  set(RDKAFKA_LIB "${RDKAFKA_LIB}")
elseif(DEFINED RDKAFKA_ROOT)
  find_library(RDKAFKA_LIB
    NAMES rdkafka librdkafka
    PATHS "${RDKAFKA_ROOT}/lib"
    NO_DEFAULT_PATH)
  if(NOT RDKAFKA_LIB)
    file(GLOB_RECURSE RDKAFKA_LIB_CANDIDATES
      "${RDKAFKA_ROOT}/*rdkafka*.lib")
    foreach(candidate ${RDKAFKA_LIB_CANDIDATES})
      get_filename_component(candidate_name "${candidate}" NAME_WE)
      if(candidate_name STREQUAL "rdkafka" OR candidate_name STREQUAL "librdkafka")
        set(RDKAFKA_LIB "${candidate}")
        break()
      endif()
    endforeach()
  endif()
else()
  find_library(RDKAFKA_LIB NAMES rdkafka)
endif()

if(NOT RDKAFKA_LIB)
  message(FATAL_ERROR "librdkafka not found. Set -DRDKAFKA_ROOT=/opt/librdkafka-2.4.0")
endif()

target_link_libraries(agent_consumer PRIVATE "${RDKAFKA_LIB}" ${PLATFORM_LIBS})
