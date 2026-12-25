cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "ble_mesh_winrt.cpp"
  "win_audio_stream.cpp"
  "win_camera_stream.cpp"
  "win_desktop_bridge.cpp"
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE
  "dwmapi.lib"
  "shell32.lib"
  "windowsapp.lib"
  "bcrypt.lib"
  "mfplat.lib"
  "mfreadwrite.lib"
  "mfuuid.lib"
  "mf.lib"
  "windowscodecs.lib"
  "ole32.lib"
  "oleaut32.lib"
  "strmiids.lib"
  "winmm.lib"
  "ws2_32.lib"
)
set_source_files_properties("ble_mesh_winrt.cpp" "win_desktop_bridge.cpp" PROPERTIES
  COMPILE_OPTIONS "/EHsc;/U_HAS_EXCEPTIONS;/W3"
)
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Lightweight native Win32/Winsock/WinRT system-tray daemon (zero Flutter/Skia/GPU deps).
add_executable(tapsend_tray WIN32
  "tray_daemon.cpp"
  "tray_daemon.rc"
  "runner.exe.manifest"
)
target_compile_features(tapsend_tray PUBLIC cxx_std_17)
target_compile_definitions(tapsend_tray PRIVATE
  "UNICODE"
  "_UNICODE"
  "NOMINMAX"
  "WIN32_LEAN_AND_MEAN"
  "_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS"
)
target_compile_options(tapsend_tray PRIVATE /EHsc /W3)
target_include_directories(tapsend_tray PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(tapsend_tray PRIVATE
  "ws2_32.lib"
  "iphlpapi.lib"
  "shell32.lib"
  "windowsapp.lib"
  "bcrypt.lib"
  "ole32.lib"
  "advapi32.lib"
  "user32.lib"
)

