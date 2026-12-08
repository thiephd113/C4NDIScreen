cmake_minimum_required(VERSION 3.22.1)
project(c4ndi)

if(NOT NDI_SDK_DIR)
  message(FATAL_ERROR "Thiếu NDI_SDK_DIR (thư mục NDI SDK for Android)")
endif()

add_library(ndi SHARED IMPORTED)
set_target_properties(ndi PROPERTIES IMPORTED_LOCATION ${NDI_SDK_DIR}/lib/${ANDROID_ABI}/libndi.so)

add_library(c4ndi SHARED ndi_jni.cpp)
target_include_directories(c4ndi PRIVATE ${NDI_SDK_DIR}/include)
target_link_libraries(c4ndi ndi log)
