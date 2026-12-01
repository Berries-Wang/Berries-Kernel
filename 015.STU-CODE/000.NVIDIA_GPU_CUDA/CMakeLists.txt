cmake_minimum_required(VERSION 3.22)

# 1. 自动定位 nvcc（当 /usr/local/cuda/bin 未加入 PATH 时也能直接 cmake 配置）
if(NOT DEFINED CMAKE_CUDA_COMPILER AND NOT DEFINED ENV{CUDACXX})
    find_program(_NVCC_HINT NAMES nvcc HINTS /usr/local/cuda/bin ENV CUDA_PATH PATH_SUFFIXES bin)
    if(_NVCC_HINT)
        set(CMAKE_CUDA_COMPILER "${_NVCC_HINT}" CACHE FILEPATH "CUDA compiler")
    endif()
    unset(_NVCC_HINT)
endif()

# 2. 在 project(... LANGUAGES CUDA) 之前确定目标 GPU 架构：
#    - CMake >= 3.24 可直接使用 native
#    - CMake 3.22 不支持 native，且默认 sm_52 已被 CUDA 13.0 移除，因此通过 nvidia-smi 自动探测本机算力
if(NOT DEFINED CMAKE_CUDA_ARCHITECTURES AND NOT DEFINED ENV{CUDAARCHS})
    if(CMAKE_VERSION VERSION_GREATER_EQUAL 3.24)
        set(CMAKE_CUDA_ARCHITECTURES native CACHE STRING "Target CUDA architectures")
    else()
        find_program(_NVIDIA_SMI nvidia-smi)
        if(_NVIDIA_SMI)
            execute_process(
                COMMAND ${_NVIDIA_SMI} --query-gpu=compute_cap --format=csv,noheader
                OUTPUT_VARIABLE _GPU_CC_RAW
                RESULT_VARIABLE _GPU_CC_RES
                OUTPUT_STRIP_TRAILING_WHITESPACE
                ERROR_QUIET
            )
            if(_GPU_CC_RES EQUAL 0 AND _GPU_CC_RAW)
                # 取第一张卡的计算能力，如 "8.9" -> "89"
                string(REGEX MATCH "[0-9]+\\.[0-9]+" _FIRST_CC "${_GPU_CC_RAW}")
                string(REPLACE "." "" _DETECTED_ARCH "${_FIRST_CC}")
            endif()
        endif()
        if(_DETECTED_ARCH)
            set(CMAKE_CUDA_ARCHITECTURES "${_DETECTED_ARCH}" CACHE STRING "Target CUDA architectures")
            message(STATUS "Auto-detected GPU compute capability -> CMAKE_CUDA_ARCHITECTURES=${CMAKE_CUDA_ARCHITECTURES}")
        else()
            set(CMAKE_CUDA_ARCHITECTURES "75;80;86;89" CACHE STRING "Target CUDA architectures")
            message(STATUS "No GPU detected via nvidia-smi -> fallback CMAKE_CUDA_ARCHITECTURES=${CMAKE_CUDA_ARCHITECTURES}")
        endif()
        unset(_NVIDIA_SMI)
        unset(_GPU_CC_RAW)
        unset(_GPU_CC_RES)
        unset(_FIRST_CC)
        unset(_DETECTED_ARCH)
    endif()
endif()

project(cuda_compute_and_transfer_demos LANGUAGES CXX CUDA)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type (Debug/Release/RelWithDebInfo)" FORCE)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(CMAKE_CUDA_STANDARD 17)
set(CMAKE_CUDA_STANDARD_REQUIRED ON)
set(CMAKE_CUDA_EXTENSIONS OFF)

# 默认是否把 §6.2 Tile demo 纳入默认构建（CUDA Toolkit >= 13.3 时自动开启）
set(_TILE_DEFAULT OFF)
if(CMAKE_CUDA_COMPILER_VERSION VERSION_GREATER_EQUAL 13.3)
    set(_TILE_DEFAULT ON)
endif()
option(BUILD_TILE_DEMO "Include 06_tile_vec_add in default build (requires CUDA Toolkit >= 13.3)" ${_TILE_DEFAULT})

# 公共头文件接口库
add_library(cuda_demo_common INTERFACE)
target_include_directories(cuda_demo_common INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/common")

set(SIMT_DEMOS
    01_explicit_memcpy
    02_unified_memory
    03_async_streams
    04_mapped_zero_copy
    05_parallel_reduction
)

enable_testing()

set(_RUN_ALL_DEPS)
set(_RUN_ALL_CMDS)
set(_RUN_FAST_CMDS)

foreach(demo IN LISTS SIMT_DEMOS)
    add_executable(${demo} "src/${demo}.cu")
    target_link_libraries(${demo} PRIVATE cuda_demo_common)

    # 单个 demo 运行目标（默认 GPU 持续跑 10s；可通过环境变量 DEMO_SECONDS=5 覆盖）
    add_custom_target(run-${demo}
        COMMAND $<TARGET_FILE:${demo}>
        DEPENDS ${demo}
        USES_TERMINAL
        COMMENT "Running ${demo} (set DEMO_SECONDS=<N> to override default 10s)"
    )

    # CTest 快速回归测试（--seconds 0）
    add_test(NAME ${demo} COMMAND ${demo} --seconds 0)

    list(APPEND _RUN_ALL_DEPS ${demo})
    list(APPEND _RUN_ALL_CMDS COMMAND $<TARGET_FILE:${demo}>)
    list(APPEND _RUN_FAST_CMDS COMMAND $<TARGET_FILE:${demo}> --seconds 0)
endforeach()

# 依次运行全部 01~05（默认每个持续 10s，可通过 DEMO_SECONDS 覆盖）
add_custom_target(run
    ${_RUN_ALL_CMDS}
    DEPENDS ${_RUN_ALL_DEPS}
    USES_TERMINAL
    COMMENT "Running all SIMT demos (01~05)"
)

# 快速校验全部 01~05（跳过 10s 观察阶段）
add_custom_target(run-fast
    ${_RUN_FAST_CMDS}
    DEPENDS ${_RUN_ALL_DEPS}
    USES_TERMINAL
    COMMENT "Running all SIMT demos in fast verification mode (--seconds 0)"
)

# §6.2 CUDA Tile C++ 示例（CUDA < 13.3 时默认 EXCLUDE_FROM_ALL，仍可显式 --target 06_tile_vec_add）
if(BUILD_TILE_DEMO)
    add_executable(06_tile_vec_add src/06_tile_vec_add.cu)
else()
    add_executable(06_tile_vec_add EXCLUDE_FROM_ALL src/06_tile_vec_add.cu)
endif()
target_link_libraries(06_tile_vec_add PRIVATE cuda_demo_common)

add_custom_target(run-tile
    COMMAND $<TARGET_FILE:06_tile_vec_add>
    DEPENDS 06_tile_vec_add
    USES_TERMINAL
    COMMENT "Running 06_tile_vec_add (requires CUDA Toolkit >= 13.3)"
)
