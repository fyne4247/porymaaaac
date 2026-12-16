# Use the Apple SDK pinned by clap-wrapper. The generic wrapper at this revision
# ignores request_restart, which the instrument needs for its Reload button.
guarantee_auv2sdk()

add_library(poryaaaa-au MODULE plugin/au/PoryaaaaAU.mm ${PLUGIN_SOURCES})
target_include_directories(poryaaaa-au PRIVATE ${PLUGIN_INCLUDE_DIRS})
target_link_libraries(poryaaaa-au PRIVATE clap base-sdk-auv2
    "-framework AudioToolbox" "-framework CoreMIDI"
    "-framework Cocoa" "-framework OpenGL" "-framework CoreVideo")
set_source_files_properties(plugin/au/PoryaaaaAU.mm PROPERTIES COMPILE_OPTIONS -fobjc-arc)
# Objective-C classes are process-global. Avoid registering the same Pugl
# classes as an unrelated plug-in loaded into the same host.
target_compile_definitions(poryaaaa-au PRIVATE PUGL_STATIC PORYAAAA_AU
    PuglWrapperView=PoryaaaaAUWrapperView PuglOpenGLView=PoryaaaaAUOpenGLView
    PuglWindow=PoryaaaaAUWindow PuglWindowDelegate=PoryaaaaAUWindowDelegate
    PuglStubView=PoryaaaaAUStubView)
# Let CMake generate the correct Info.plist even when reconfiguring an
# up-to-date target. Copying it only after linking can invalidate a signature.
set_target_properties(poryaaaa-au PROPERTIES
    BUNDLE TRUE BUNDLE_EXTENSION component PREFIX "" OUTPUT_NAME poryaaaa
    OBJCXX_STANDARD 17 OBJCXX_STANDARD_REQUIRED YES
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_LIST_DIR}/Info.plist"
    XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
target_link_options(poryaaaa-au PRIVATE "LINKER:-exported_symbol,_PoryaaaaAUFactory")

# Include the license notices and sign the completed bundle for local use.
# Building never writes to a plug-in installation directory.
get_target_property(au_sdk_include base-sdk-auv2 INTERFACE_INCLUDE_DIRECTORIES)
set(au_licenses "$<TARGET_BUNDLE_CONTENT_DIR:poryaaaa-au>/Resources/Licenses")
set(au_notices
    "${CMAKE_CURRENT_SOURCE_DIR}/LICENSE"
    "${CMAKE_CURRENT_SOURCE_DIR}/THIRD_PARTY_LICENSES.md"
    "${CMAKE_CURRENT_SOURCE_DIR}/licenses/LGPL-2.1.txt"
    "${CMAKE_CURRENT_SOURCE_DIR}/licenses/MPL-2.0.txt"
    "${CMAKE_CURRENT_SOURCE_DIR}/licenses/Pugl.txt")
set_property(TARGET poryaaaa-au APPEND PROPERTY LINK_DEPENDS
    "${CMAKE_CURRENT_LIST_DIR}/Info.plist" ${au_notices}
    "${au_sdk_include}/../LICENSE.txt" "${IMGUI_DIR}/LICENSE.txt"
    "${CMAKE_CURRENT_SOURCE_DIR}/clap-sdk/LICENSE")
add_custom_command(TARGET poryaaaa-au POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E make_directory "${au_licenses}"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${au_notices} "${au_licenses}"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
        "${au_sdk_include}/../LICENSE.txt" "${au_licenses}/AudioUnitSDK.txt"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
        "${IMGUI_DIR}/LICENSE.txt" "${au_licenses}/ImGui.txt"
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
        "${CMAKE_CURRENT_SOURCE_DIR}/clap-sdk/LICENSE" "${au_licenses}/CLAP.txt"
    COMMAND /usr/bin/codesign --force --sign - "$<TARGET_BUNDLE_DIR:poryaaaa-au>"
    VERBATIM)

add_executable(poryaaaa_au_tests EXCLUDE_FROM_ALL test/test_au.mm)
set_target_properties(poryaaaa_au_tests PROPERTIES OBJCXX_STANDARD 17 OBJCXX_STANDARD_REQUIRED YES)
target_compile_options(poryaaaa_au_tests PRIVATE -fobjc-arc)
target_link_libraries(poryaaaa_au_tests PRIVATE "-framework AudioToolbox" "-framework Cocoa")
add_custom_target(check-au
    COMMAND /usr/bin/codesign --verify --strict --all-architectures "$<TARGET_BUNDLE_DIR:poryaaaa-au>"
    COMMAND poryaaaa_au_tests "$<TARGET_BUNDLE_DIR:poryaaaa-au>"
    DEPENDS poryaaaa-au poryaaaa_au_tests
    VERBATIM)
