cmake_minimum_required(VERSION 3.14.0)

# Build a 32-bit Windows executable
set(WINDOWS_32BIT 0)

# Build with release optimizations (Mac/Linux)
set(MAC_LINUX_RELEASE 1)

# Project setup
set(CMAKE_CXX_STANDARD 17)
# Reforged CI builds Qt 5.15.19 (KDE lts-lgpl) via Setup.sh/Setup.ps1
set(QT_VERSION "5.15.19")
if (WIN32)
	set(CMAKE_CONFIGURATION_TYPES "Debug" "RelWithDebInfo" "Release")
	if (WINDOWS_32BIT)
		set(PLATFORM "Win32")
		set(WIN_EXT_FOLDER "Win32")
		set(QT_VERSION "${QT_VERSION}-Win32")
	else()
		set(PLATFORM "x64")
		set(WIN_EXT_FOLDER "Win64")
	endif()
	set(CMAKE_GENERATOR_PLATFORM ${PLATFORM})
elseif (NOT APPLE)
	# Reforged CI: resolve the installed clang instead of hardcoding clang-12
	set(CMAKE_CXX_COMPILER "/usr/bin/clang++" CACHE FILEPATH "Linux C++ compiler" FORCE)
endif()

project(Mine-imator LANGUAGES CXX)
add_definitions("-DBUILD_FOLDER=QString(\"${CMAKE_BINARY_DIR}\")")
add_definitions("-DPROJECT_NAME=\"${PROJECT_NAME}\"")

# Platform specific configurations
if (WIN32)

	message("Windows platform (${PLATFORM})")
	add_definitions("-DOS_WINDOWS" /MP /bigobj /openmp)
	add_definitions("-DDEBUG_MODE=$<$<CONFIG:Debug>:1>$<$<CONFIG:RelWithDebInfo>:1>$<$<CONFIG:Release>:0>")
	add_definitions("-DRELEASE_MODE=!DEBUG_MODE")

	set(DEV_DIR $ENV{DEV_DIR})
	set(EXT_DIR "${CMAKE_SOURCE_DIR}/External/${WIN_EXT_FOLDER}")
	set(LIBS "${EXT_DIR}/zip.lib" "${EXT_DIR}/zlibstatic.lib" "${EXT_DIR}/OpenAL32.lib" "${EXT_DIR}/libx264.lib") # Zip, OpenAL, x264 (precompiled)
	set(LIBS ${LIBS} "Mf" "Mfplat" "mfuuid" "strmiids") # FFmpeg dependencies
	set(LIBS ${LIBS} "d3d11.lib" "$<$<CONFIG:Debug>:d3dcompiler.lib>$<$<CONFIG:RelWithDebInfo>:d3dcompiler.lib>") # Direct3D 11
	set(APPICON_RC "${CMAKE_SOURCE_DIR}/Asset/Icons/appicon.rc")
	set(CMAKE_MFC_FLAG 1)
	set_property(GLOBAL PROPERTY USE_FOLDERS ON)
	
	set(CMAKE_CXX_FLAGS_DEBUG "/ZI /Ob0 /Od /RTC1 /MT")
	set(CMAKE_CXX_FLAGS_RELWITHDEBINFO "/ZI /O2 /Ob1 /DNDEBUG /MT")
	set(CMAKE_CXX_FLAGS_RELEASE "/O2 /Ot /Ox /DNDEBUG /MT")
	set(CMAKE_CXX_FLAGS_DEBUG_WIN32 ${CMAKE_CXX_FLAGS_DEBUG})
	set(CMAKE_CXX_FLAGS_RELWITHDEBINFO_WIN32 ${CMAKE_CXX_FLAGS_RELWITHDEBINFO})
	set(CMAKE_CXX_FLAGS_RELEASE_WIN32 ${CMAKE_CXX_FLAGS_RELEASE})

else()

	if (DEFINED ENV{DEV_DIR})
		set(DEV_DIR "$ENV{DEV_DIR}")
	else()
		set(DEV_DIR "$ENV{HOME}/Dev")
	endif()
	add_definitions("-DOS_UNIX")
	add_compile_options("-Wall")
	add_compile_options("-Wno-overloaded-virtual")
	add_compile_options("-Wno-parentheses")
	add_compile_options("-Wno-sometimes-uninitialized")
	add_compile_options("-Wno-reorder-ctor")
	add_compile_options("-Wno-switch")
	add_compile_options("-Wno-unknown-pragmas")

	if (MAC_LINUX_RELEASE)
		add_compile_options("-O3")
		add_compile_options("-DNDEBUG")
		add_definitions("-DDEBUG_MODE=0")
		add_definitions("-DRELEASE_MODE=1")
	else()
		add_compile_options("-O0")
		add_compile_options("-g")
		add_definitions("-DDEBUG_MODE=1")
		add_definitions("-DRELEASE_MODE=0")
	endif()

	if(APPLE)

		message("Mac platform")
		add_definitions("-DOS_MAC")
		set(EXT_DIR "${CMAKE_SOURCE_DIR}/External/Mac")
	
		# FFmpeg dependencies
		set(LIBS ${LIBS} "iconv")
		set(LIBS ${LIBS} "-framework AudioToolBox")
		set(LIBS ${LIBS} "-framework VideoToolBox")
		set(LIBS ${LIBS} "-framework CoreMedia")
		set(LIBS ${LIBS} "-framework CoreAudio")
		set(LIBS ${LIBS} "-framework VideoDecodeAcceleration")
		set(LIBS ${LIBS} "${EXT_DIR}/libx264.a")
	
	else()

		message("Linux platform")
		set(EXT_DIR "${CMAKE_SOURCE_DIR}/External/Linux")
		set(LIBS ${LIBS} "-lvdpau -lva -lva-drm -lva-x11 -lsndio -lgnutls -lnettle")
		set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} -Wl,-rpath='$ORIGIN'/Data") # Find .so in Data folder

	endif()

	set(LIBS ${LIBS} "${EXT_DIR}/libz.a" "${EXT_DIR}/libzip.a" "${EXT_DIR}/libopenal.a") # Zip, OpenAL (precompiled)
	set(LIBS ${LIBS} "bz2" "lzma") # Zip dependencies
	
	# Add OpenMP
	if(APPLE)
		# Reforged CI: resolve libomp from Homebrew; x86_64 builds link the
		# committed External/Mac/libomp.dylib and get patched at install time
		execute_process(COMMAND brew --prefix libomp
			RESULT_VARIABLE LIBOMP_RESULT
			OUTPUT_VARIABLE LIBOMP_PREFIX OUTPUT_STRIP_TRAILING_WHITESPACE)
		if(NOT LIBOMP_RESULT EQUAL 0 OR NOT EXISTS "${LIBOMP_PREFIX}/include/omp.h")
			message(FATAL_ERROR "Homebrew libomp was not found")
		endif()
		if(CMAKE_OSX_ARCHITECTURES STREQUAL "x86_64")
			set(OPENMP_RUNTIME_LIBRARY "${EXT_DIR}/libomp.dylib")
			set(OPENMP_LINKED_LIBRARY "/usr/local/opt/libomp/lib/libomp.dylib")
		else()
			set(OPENMP_RUNTIME_LIBRARY "${LIBOMP_PREFIX}/lib/libomp.dylib")
			set(OPENMP_LINKED_LIBRARY "${OPENMP_RUNTIME_LIBRARY}")
		endif()
		if(NOT EXISTS "${OPENMP_RUNTIME_LIBRARY}")
			message(FATAL_ERROR "OpenMP runtime was not found at ${OPENMP_RUNTIME_LIBRARY}")
		endif()
		set(OpenMP_libomp_LIBRARY "${OPENMP_RUNTIME_LIBRARY}" CACHE FILEPATH "" FORCE)
		set(OpenMP_CXX_INCLUDE_DIR "${LIBOMP_PREFIX}/include" CACHE PATH "" FORCE)
	endif()
	find_package(OpenMP REQUIRED COMPONENTS CXX)
	set(LIBS ${LIBS} OpenMP::OpenMP_CXX)

endif()

message("DEV_DIR = ${DEV_DIR}")
message("EXT_DIR = ${EXT_DIR}")

# Add Qt (installed by Setup.sh/Setup.ps1 into Qt/<version>/install)
set(Qt_DIR "${DEV_DIR}/Qt/${QT_VERSION}/install")
message("Qt_DIR = ${Qt_DIR}")
set(CMAKE_PREFIX_PATH ${Qt_DIR})
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
set(CMAKE_AUTOUIC OFF)
find_package(Qt5 COMPONENTS Widgets Gui Network REQUIRED)
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} ${Qt5Widgets_EXECUTABLE_COMPILE_FLAGS}")
add_definitions(${Qt5Widgets_DEFINITIONS})
set(LIBS ${LIBS} Qt5::Widgets Qt5::Network)

# Sprite frames are NOT committed (CppProject/Asset/Sprites is gitignored);
# the GameMaker source PNGs are copied into it at configure time using the
# CppGen assets manifest, so the asset glob below finds them and embeds them
# into index.qrc. Without this, every ":/Sprites/..." resource is missing at
# runtime: sprite images load as null and the first SpriteFont creation
# (new_minecraft_font during startup) crashes on a null texture page location.
get_filename_component(REPO_DIR "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
if(WIN32)
	set(CPPGEN_EXE "${REPO_DIR}/CppGen/Win64/CppGen.exe")
elseif(APPLE)
	set(CPPGEN_EXE "${REPO_DIR}/CppGen/Mac/CppGen")
else()
	set(CPPGEN_EXE "${REPO_DIR}/CppGen/Linux/CppGen")
endif()
set(CPPGEN_ASSET_MANIFEST "${CMAKE_CURRENT_SOURCE_DIR}/Generated/Assets.cmake")
if(EXISTS "${CPPGEN_EXE}")
	execute_process(
		COMMAND "${CPPGEN_EXE}" "${REPO_DIR}" "${REPO_DIR}/CppGen/gml.json" "--assets-manifest"
		WORKING_DIRECTORY "${REPO_DIR}"
		RESULT_VARIABLE CPPGEN_ASSET_MANIFEST_RESULT
	)
	if(NOT CPPGEN_ASSET_MANIFEST_RESULT EQUAL 0)
		message(FATAL_ERROR "CppGen failed to generate the assets manifest (exit ${CPPGEN_ASSET_MANIFEST_RESULT}).")
	endif()
endif()
if(NOT EXISTS "${CPPGEN_ASSET_MANIFEST}")
	message(FATAL_ERROR
		"Assets manifest not found at ${CPPGEN_ASSET_MANIFEST}.\n"
		"Run CppGen first (Setup.ps1 CppGen on Windows, Setup.sh CppGen on macOS/Linux).")
endif()
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CPPGEN_ASSET_MANIFEST}")
include("${CPPGEN_ASSET_MANIFEST}")
foreach(SPRITE_ENTRY IN LISTS CPPGEN_SPRITE_RESOURCE_ENTRIES)
	string(REPLACE "|" ";" SPRITE_ENTRY_PARTS "${SPRITE_ENTRY}")
	list(GET SPRITE_ENTRY_PARTS 0 SPRITE_SOURCE)
	list(GET SPRITE_ENTRY_PARTS 1 SPRITE_ALIAS)
	set(SPRITE_SOURCE_FILE "${REPO_DIR}/${SPRITE_SOURCE}")
	if(NOT EXISTS "${SPRITE_SOURCE_FILE}")
		message(FATAL_ERROR "Sprite frame source missing: ${SPRITE_SOURCE_FILE}")
	endif()
	configure_file("${SPRITE_SOURCE_FILE}" "${CMAKE_CURRENT_SOURCE_DIR}/Asset/${SPRITE_ALIAS}" COPYONLY)
endforeach()

# Find sprite and shader assets and create a project
file(GLOB_RECURSE ASSETS RELATIVE "${CMAKE_SOURCE_DIR}" "*.png" "*.vsh" "*.fsh" "*.d3d")
source_group(TREE "${CMAKE_SOURCE_DIR}/Asset" FILES ${ASSETS})
add_custom_target(Assets SOURCES ${ASSETS})

# Generate index.qrc file to embed assets into executable
set(INDEX_XML "<!-- Note: Auto-generated, do not modify! -->\n<RCC>\n\t<qresource prefix=\"/\">")
foreach(CURRENT_ASSET ${ASSETS})
	string(REGEX REPLACE "Asset/" "" CURRENT_ASSET "${CURRENT_ASSET}")
	set(INDEX_XML "${INDEX_XML}\n\t\t<file>${CURRENT_ASSET}</file>")
endforeach()
set(INDEX_XML "${INDEX_XML}\n\t</qresource>\n</RCC>")

set(QT_INDEX_FILE "${CMAKE_SOURCE_DIR}/Asset/index.qrc")
file(REMOVE ${QT_INDEX_FILE})
file(WRITE ${QT_INDEX_FILE} "${INDEX_XML}")
add_definitions(-DASSETS_DIR="${CMAKE_SOURCE_DIR}/Asset")

# Add external libraries
set(INCLUDE_DIRS ${CMAKE_SOURCE_DIR})
set(INCLUDE_DIRS ${INCLUDE_DIRS} ${Qt5Widgets_INCLUDE_DIRS})
set(INCLUDE_DIRS ${INCLUDE_DIRS} "${CMAKE_SOURCE_DIR}/External")
set(INCLUDE_DIRS ${INCLUDE_DIRS} "${DEV_DIR}/Libzip/libzip-1.9.2/lib")
set(INCLUDE_DIRS ${INCLUDE_DIRS} "${DEV_DIR}/FreeType/freetype-2.9.1/include")
set(INCLUDE_DIRS ${INCLUDE_DIRS} "${DEV_DIR}/FFmpeg/ffmpeg-5.0")
set(INCLUDE_DIRS ${INCLUDE_DIRS} "${DEV_DIR}/OpenAL/openal-soft-1.22.0/include")

# Add FFmpeg (precompiled)
set(LIBS ${LIBS} "${EXT_DIR}/libavformat.a")
set(LIBS ${LIBS} "${EXT_DIR}/libavcodec.a")
set(LIBS ${LIBS} "${EXT_DIR}/libswresample.a")
set(LIBS ${LIBS} "${EXT_DIR}/libswscale.a")
set(LIBS ${LIBS} "${EXT_DIR}/libavutil.a")

# TensorFlow Lite (in-app video-to-mocap conversion). TFLITE_ROOT must
# contain the TensorFlow Lite headers (tensorflow/lite/...) and the
# libraries built by the Setup scripts' TensorFlow action: on Windows
# the individual archives under lib/ (MSVC's linker iterates them to
# closure), elsewhere the single merged libtensorflow_lite_all.a that
# GNU ld needs. Without it the app still builds and runs;
# mocap_video_convert then fails gracefully and the GML layer shows
# the regular import-failed toast.
if (NOT DEFINED TFLITE_ROOT)
	if (DEFINED ENV{TFLITE_ROOT})
		set(TFLITE_ROOT "$ENV{TFLITE_ROOT}")
	else()
		set(TFLITE_ROOT "${DEV_DIR}/TensorFlow/deploy")
	endif()
endif()
if (EXISTS "${TFLITE_ROOT}/tensorflow/lite/core/c/c_api.h")
	add_definitions(-DTFLITE_AVAILABLE)
	set(INCLUDE_DIRS ${INCLUDE_DIRS} "${TFLITE_ROOT}")
	if (WIN32)
		# The Windows deploy ships every archive separately under lib\;
		# MSVC's linker iterates the library list until closure, so the
		# circular dependencies between them resolve without merging
		file(GLOB TFLITE_LIBS "${TFLITE_ROOT}/lib/*.lib")
		if (NOT TFLITE_LIBS)
			message(FATAL_ERROR "TensorFlow Lite deploy at ${TFLITE_ROOT} has no archives in lib/")
		endif()
		set(LIBS ${LIBS} ${TFLITE_LIBS})
	else()
		set(LIBS ${LIBS} "${TFLITE_ROOT}/libtensorflow_lite_all.a")
	endif()
else()
	message("TensorFlow Lite not found at ${TFLITE_ROOT} - the video motion capture import will be disabled")
endif()

if(UNIX AND NOT APPLE) # Linux only (Win64 links libx264.lib, Mac has its own libx264.a)
	# Static x264 matching the API the precompiled libavcodec was built against
	# (x264_encoder_open_155); system libx264 (API 164+) cannot satisfy it.
	set(LIBS ${LIBS} "${EXT_DIR}/libx264.a")
	# Resolve zlib symbols needed by the static FFmpeg/libzip archives
	# (libz.a is listed before them, so its members are never pulled)
	set(LIBS ${LIBS} "-lz")
endif()

# Add C++ sources
file(GLOB_RECURSE SRCS RELATIVE "${CMAKE_SOURCE_DIR}" "*.cpp" "*.hpp")
if (NOT EXISTS "${TFLITE_ROOT}/tensorflow/lite/core/c/c_api.h")
	# The tracking core hard-includes the TensorFlow Lite C API; the
	# GML bridge stays compiled and fails the call gracefully
	list(FILTER SRCS EXCLUDE REGEX "Gml/MocapVideoCore\\.(cpp|hpp)$")
endif()
source_group(TREE "${CMAKE_SOURCE_DIR}" PREFIX ${PROJECT_NAME} FILES ${SRCS})
qt5_add_resources(SRCS ${QT_INDEX_FILE})

# Create executable
add_executable(${PROJECT_NAME} ${SRCS} ${APPICON_RC})
target_precompile_headers(${PROJECT_NAME} PUBLIC "Common.hpp")
target_include_directories(${PROJECT_NAME} PUBLIC ${INCLUDE_DIRS})
target_link_libraries(${PROJECT_NAME} ${LIBS})

# Project file settings
set_property(TARGET ${PROJECT_NAME} PROPERTY WIN32_EXECUTABLE "$<$<CONFIG:Debug>:0>$<$<CONFIG:Release>:1>")
set_directory_properties(PROPERTIES VS_STARTUP_PROJECT Mine-imator)
if (WIN32 AND WINDOWS_32BIT)
	set_target_properties(${PROJECT_NAME} PROPERTIES
		LIBRARY_OUTPUT_DIRECTORY_RELEASE "${CMAKE_BINARY_DIR}/Release-Win32"
		RUNTIME_OUTPUT_DIRECTORY_RELEASE "${CMAKE_BINARY_DIR}/Release-Win32"
	)
elseif (APPLE)
	set_target_properties(${PROJECT_NAME} PROPERTIES
		LIBRARY_OUTPUT_DIRECTORY_DEBUG "${CMAKE_BINARY_DIR}"
		RUNTIME_OUTPUT_DIRECTORY_DEBUG "${CMAKE_BINARY_DIR}"
	)
endif()

# Installation layout (Reforged CI; used by cmake --install in Setup.sh/Setup.ps1)
get_filename_component(REPO_DIR "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
set(DATAFILES_SOURCE_DIR "${REPO_DIR}/GmProject/datafiles")
set(INSTALL_DIR "${REPO_DIR}/install")
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
	set(CMAKE_INSTALL_PREFIX "${INSTALL_DIR}/Mine-imator"
		CACHE PATH "Mine-imator installation directory" FORCE)
endif()
install(TARGETS ${PROJECT_NAME}
	RUNTIME DESTINATION "."
	BUNDLE DESTINATION "."
)
install(DIRECTORY
	"${DATAFILES_SOURCE_DIR}/Data"
	"${DATAFILES_SOURCE_DIR}/Particles"
	DESTINATION "."
	PATTERN "Libraries" EXCLUDE
)
if(EXISTS "${DATAFILES_SOURCE_DIR}/Schematics")
	install(DIRECTORY "${DATAFILES_SOURCE_DIR}/Schematics" DESTINATION ".")
endif()
install(DIRECTORY DESTINATION "Skins")

if(WIN32)
	install(FILES "${EXT_DIR}/vcomp140.dll" DESTINATION ".")
	install(DIRECTORY DESTINATION "Projects")
elseif(APPLE)
	install(FILES "${OPENMP_RUNTIME_LIBRARY}" DESTINATION "Data/Libraries" RENAME "libomp.dylib")
	set(OPENMP_INSTALLED_EXECUTABLE "\${CMAKE_INSTALL_PREFIX}/Mine-imator")
	install(CODE
		"execute_process(
			COMMAND \"${CMAKE_INSTALL_NAME_TOOL}\"
				-change
				\"${OPENMP_LINKED_LIBRARY}\"
				\"@executable_path/Data/Libraries/libomp.dylib\"
				\"${OPENMP_INSTALLED_EXECUTABLE}\"
				RESULT_VARIABLE OPENMP_PATCH_RESULT
		)
		if(NOT OPENMP_PATCH_RESULT EQUAL 0)
			message(FATAL_ERROR \"Could not patch the installed OpenMP library path\")
		endif()"
	)
else()
	install(DIRECTORY "${EXT_DIR}/" DESTINATION "Data/Libraries"
		FILES_MATCHING PATTERN "*.so*"
	)
endif()
