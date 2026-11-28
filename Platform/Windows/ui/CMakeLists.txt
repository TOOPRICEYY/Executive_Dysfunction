include(FetchContent)
if(MSVC)
    add_compile_options(/utf-8)
endif()
# Pinned archives and hashes, not a floating SDK or downloaded build script.
FetchContent_Declare(holdfast_webview2
    URL https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.3650.58/microsoft.web.webview2.1.0.3650.58.nupkg
    URL_HASH SHA256=911a472128c82ac8baa0c486c23342cc9dd6e7dc50d754e676726642ca065c60
    DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
FetchContent_MakeAvailable(holdfast_webview2)
set(HOLDFAST_SHARED_UI_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../../SharedUI/dist" CACHE PATH "One built SharedUI bundle (npm ci && npm run build)")
if(NOT EXISTS "${HOLDFAST_SHARED_UI_DIR}/app.js")
    message(FATAL_ERROR "Build SharedUI once and set HOLDFAST_SHARED_UI_DIR. Do not fork its screens into the Windows project.")
endif()
if(CMAKE_GENERATOR_PLATFORM STREQUAL "ARM64")
    set(webview_arch arm64)
elseif(CMAKE_GENERATOR_PLATFORM STREQUAL "x64")
    set(webview_arch x64)
else()
    message(FATAL_ERROR "The shared UI host supports ARM64 and x64 builds.")
endif()
add_executable(HoldfastUI WIN32 HoldfastUI.cpp WorkspaceClient.cpp ../service/HoldfastService.rc)
target_compile_features(HoldfastUI PRIVATE cxx_std_20)
target_compile_definitions(HoldfastUI PRIVATE UNICODE _UNICODE)
target_include_directories(HoldfastUI PRIVATE "${holdfast_webview2_SOURCE_DIR}/build/native/include")
target_link_libraries(HoldfastUI PRIVATE nlohmann_json::nlohmann_json
    "${holdfast_webview2_SOURCE_DIR}/build/native/${webview_arch}/WebView2LoaderStatic.lib"
    advapi32 ole32 user32 shell32 shlwapi version)

# WinSparkle auto-updates (Docs/AutoUpdates.md). Pinned archive and SHA-256,
# like the dependencies above. 0.9 is the first release with EdDSA signatures.
option(HOLDFAST_AUTO_UPDATE "Link WinSparkle and check the signed update feed" ON)
set(HOLDFAST_UPDATE_FEED_URL "https://github.com/TOOPRICEYY/Executive_Dysfunction/releases/download/update-feed/appcast-windows.xml"
    CACHE STRING "The one Windows appcast URL (HTTPS only)")
set(HOLDFAST_UPDATE_PUBLIC_KEY_FILE "${CMAKE_CURRENT_SOURCE_DIR}/../../../Config/SparklePublicEDKey.txt"
    CACHE FILEPATH "Sparkle/WinSparkle public EdDSA key shared with the Mac app")
set(HOLDFAST_BUILD_NUMBER "0" CACHE STRING "Whole-number build that WinSparkle compares; raise it for every release")
option(HOLDFAST_REQUIRE_UPDATE_KEY "Fail unless a real public EdDSA key is configured (release packages)" OFF)
if(NOT HOLDFAST_BUILD_NUMBER MATCHES "^[0-9]+$")
    message(FATAL_ERROR "HOLDFAST_BUILD_NUMBER must be a whole number.")
endif()
file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/version.json"
    CONTENT "{\"version\": \"@PROJECT_VERSION@\", \"build\": @HOLDFAST_BUILD_NUMBER@}\n" @ONLY)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/version.json" DESTINATION .)
install(FILES ../scripts/Install-Update.ps1 DESTINATION scripts)
if(HOLDFAST_AUTO_UPDATE)
    if(NOT HOLDFAST_UPDATE_FEED_URL MATCHES "^https://")
        message(FATAL_ERROR "HOLDFAST_UPDATE_FEED_URL must be an https URL.")
    endif()
    set(holdfast_update_key "")
    if(EXISTS "${HOLDFAST_UPDATE_PUBLIC_KEY_FILE}")
        file(READ "${HOLDFAST_UPDATE_PUBLIC_KEY_FILE}" holdfast_update_key)
        string(STRIP "${holdfast_update_key}" holdfast_update_key)
    endif()
    string(LENGTH "${holdfast_update_key}" holdfast_update_key_length)
    if(NOT holdfast_update_key_length EQUAL 44 OR NOT holdfast_update_key MATCHES "^[A-Za-z0-9+/]+=$")
        if(HOLDFAST_REQUIRE_UPDATE_KEY)
            message(FATAL_ERROR "No Sparkle public EdDSA key in ${HOLDFAST_UPDATE_PUBLIC_KEY_FILE}; a release package must be able to verify its updates.")
        endif()
        message(WARNING "No Sparkle public EdDSA key configured: this build never checks for updates.")
        set(holdfast_update_key "")
    endif()
    FetchContent_Declare(holdfast_winsparkle
        URL https://github.com/vslavik/winsparkle/releases/download/v0.9.4/WinSparkle-0.9.4.zip
        URL_HASH SHA256=6037df37fc263bd1650a1c4949681a9d40ffe991d01f35892a406cb5d103c976
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
    FetchContent_MakeAvailable(holdfast_winsparkle)
    # The archive also carries a __MACOSX folder, so CMake may keep the top directory.
    set(winsparkle_root "${holdfast_winsparkle_SOURCE_DIR}")
    if(EXISTS "${winsparkle_root}/WinSparkle-0.9.4/include/winsparkle.h")
        set(winsparkle_root "${winsparkle_root}/WinSparkle-0.9.4")
    endif()
    if(webview_arch STREQUAL "arm64")
        set(winsparkle_bin "${winsparkle_root}/ARM64/Release")
    else()
        set(winsparkle_bin "${winsparkle_root}/x64/Release")
    endif()
    if(NOT EXISTS "${winsparkle_root}/include/winsparkle.h" OR NOT EXISTS "${winsparkle_bin}/WinSparkle.dll")
        message(FATAL_ERROR "WinSparkle archive layout not recognised under ${holdfast_winsparkle_SOURCE_DIR}.")
    endif()
    file(CONFIGURE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/generated/HoldfastUpdateConfig.h" CONTENT [=[
#pragma once
#define HOLDFAST_UPDATE_FEED_URL "@HOLDFAST_UPDATE_FEED_URL@"
#define HOLDFAST_UPDATE_PUBLIC_KEY "@holdfast_update_key@"
#define HOLDFAST_VERSION_W L"@PROJECT_VERSION@"
#define HOLDFAST_BUILD_W L"@HOLDFAST_BUILD_NUMBER@"
]=] @ONLY)
    target_compile_definitions(HoldfastUI PRIVATE HOLDFAST_AUTO_UPDATE=1)
    target_include_directories(HoldfastUI PRIVATE "${winsparkle_root}/include" "${CMAKE_CURRENT_BINARY_DIR}/generated")
    target_link_libraries(HoldfastUI PRIVATE "${winsparkle_bin}/WinSparkle.lib")
    add_custom_command(TARGET HoldfastUI POST_BUILD
        COMMAND ${CMAKE_COMMAND} -E copy_if_different "${winsparkle_bin}/WinSparkle.dll" "$<TARGET_FILE_DIR:HoldfastUI>")
    install(FILES "${winsparkle_bin}/WinSparkle.dll" DESTINATION .)
    install(FILES "${winsparkle_root}/COPYING" DESTINATION licenses RENAME WinSparkle-COPYING.txt)

    # The elevated Install-Update.ps1 re-verifies the download with this tool,
    # installed in admin-only Program Files, before extracting anything.
    # Monocypher (pinned release and SHA-256) provides RFC 8032 Ed25519.
    enable_language(C)
    FetchContent_Declare(holdfast_monocypher
        URL https://github.com/LoupVaillant/Monocypher/releases/download/4.0.2/monocypher-4.0.2.tar.gz
        URL_HASH SHA256=38d07179738c0c90677dba3ceb7a7b8496bcfea758ba1a53e803fed30ae0879c
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE)
    FetchContent_MakeAvailable(holdfast_monocypher)
    add_executable(HoldfastUpdateVerify ../tools/HoldfastUpdateVerify.cpp
        "${holdfast_monocypher_SOURCE_DIR}/src/monocypher.c"
        "${holdfast_monocypher_SOURCE_DIR}/src/optional/monocypher-ed25519.c")
    target_compile_features(HoldfastUpdateVerify PRIVATE cxx_std_20)
    target_include_directories(HoldfastUpdateVerify PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/generated"
        "${holdfast_monocypher_SOURCE_DIR}/src" "${holdfast_monocypher_SOURCE_DIR}/src/optional")
    install(TARGETS HoldfastUpdateVerify RUNTIME DESTINATION .)
    install(FILES "${holdfast_monocypher_SOURCE_DIR}/LICENCE.md" DESTINATION licenses RENAME Monocypher-LICENCE.md)
endif()

if(BUILD_TESTING)
    # Isolated sign-in harness: never installed with the production UI/service.
    add_executable(HoldfastCloudKitSignIn WIN32 CloudKitSignIn.cpp CloudKitConnection.cpp ../service/HoldfastService.rc)
    target_compile_features(HoldfastCloudKitSignIn PRIVATE cxx_std_20)
    target_compile_definitions(HoldfastCloudKitSignIn PRIVATE UNICODE _UNICODE)
    target_include_directories(HoldfastCloudKitSignIn PRIVATE "${holdfast_webview2_SOURCE_DIR}/build/native/include")
    target_link_libraries(HoldfastCloudKitSignIn PRIVATE nlohmann_json::nlohmann_json
        "${holdfast_webview2_SOURCE_DIR}/build/native/${webview_arch}/WebView2LoaderStatic.lib"
        winhttp crypt32 advapi32 ole32 user32 shell32 shlwapi version)
    add_executable(HoldfastCloudKitConnectionTests ../tests/CloudKitConnectionTests.cpp CloudKitConnection.cpp)
    target_compile_features(HoldfastCloudKitConnectionTests PRIVATE cxx_std_20)
    target_compile_definitions(HoldfastCloudKitConnectionTests PRIVATE UNICODE _UNICODE)
    target_link_libraries(HoldfastCloudKitConnectionTests PRIVATE nlohmann_json::nlohmann_json winhttp crypt32 ole32 shell32)
    add_test(NAME HoldfastCloudKitConnectionTests COMMAND HoldfastCloudKitConnectionTests)
    add_executable(HoldfastCloudKitRoundTrip ../tests/CloudKitRoundTrip.cpp CloudKitConnection.cpp)
    target_compile_features(HoldfastCloudKitRoundTrip PRIVATE cxx_std_20)
    target_compile_definitions(HoldfastCloudKitRoundTrip PRIVATE UNICODE _UNICODE)
    target_link_libraries(HoldfastCloudKitRoundTrip PRIVATE nlohmann_json::nlohmann_json winhttp crypt32 ole32 shell32)
    add_executable(HoldfastWorkspaceProbe ../tests/WorkspaceProbe.cpp WorkspaceClient.cpp)
    target_compile_features(HoldfastWorkspaceProbe PRIVATE cxx_std_20)
    target_link_libraries(HoldfastWorkspaceProbe PRIVATE nlohmann_json::nlohmann_json advapi32)
endif()
add_custom_command(TARGET HoldfastUI POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy_directory "${HOLDFAST_SHARED_UI_DIR}" "$<TARGET_FILE_DIR:HoldfastUI>/SharedUI")
install(TARGETS HoldfastUI RUNTIME DESTINATION .)
install(FILES ../scripts/Test-SharedUI.ps1 DESTINATION scripts)
install(DIRECTORY "${HOLDFAST_SHARED_UI_DIR}/" DESTINATION SharedUI)
install(FILES "${holdfast_webview2_SOURCE_DIR}/LICENSE.txt" DESTINATION licenses RENAME WebView2-LICENSE.txt OPTIONAL)
install(FILES "${holdfast_json_SOURCE_DIR}/LICENSE.MIT" DESTINATION licenses RENAME nlohmann-json-LICENSE.MIT)
