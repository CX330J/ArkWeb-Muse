cmake_minimum_required(VERSION 3.5.0)
project(arkweb_muse)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(${NATIVERENDER_ROOT_PATH}
                    ${NATIVERENDER_ROOT_PATH}/include)

# ArkTS imports this bridge as libmihomo.so.
add_library(mihomo SHARED napi_init.cpp web_egress_gate.cpp)
target_compile_definitions(mihomo PRIVATE MUSE_OHOS_NETWORK_BINDING=1)
set_target_properties(mihomo PROPERTIES
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN ON)
target_link_options(mihomo PRIVATE
    "-Wl,--version-script=${CMAKE_CURRENT_SOURCE_DIR}/mihomo_exports.map")

# Link against the OHOS runtime libraries.
target_link_libraries(mihomo PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnet_connection.so
)

# ---------------------------------------------------------------------------
# About libmihomo_core.so (Go c-shared kernel)
#
# Deliberately NOT declared here as an IMPORTED library to link against.
# Our NAPI layer uses runtime dlopen("libmihomo_core.so") + dlsym instead of
# compile-time binding. Two practical benefits:
#   1) If the kernel is missing or fails to load, the app still starts normally
#      and only proxy calls report errors - instead of the whole package failing
#      at dynamic-link time;
#   2) Swapping kernel versions only requires replacing
#      libs/arm64-v8a/libmihomo_core.so, no C++ rebuild needed.
#
# libmihomo_core.so is packaged into the HAP by hvigor from
# entry/libs/arm64-v8a/ automatically, and lands under
# <bundleCodeDir>/libs/arm64-v8a/ at runtime (see napi_init.cpp).
# ---------------------------------------------------------------------------
