# Build the Go sidecar, or bundle an explicitly supplied binary.
set(BT_LAN_EXECUTABLE "" CACHE FILEPATH "Prebuilt Windows x64 bt_lan executable")
if (DEFINED ENV{BT_LAN_EXECUTABLE} AND NOT "$ENV{BT_LAN_EXECUTABLE}" STREQUAL "")
    file(TO_CMAKE_PATH "$ENV{BT_LAN_EXECUTABLE}" BT_LAN_EXECUTABLE)
endif ()

if (NOT BT_LAN_EXECUTABLE)
    find_program(BT_LAN_GO_EXECUTABLE NAMES go
            HINTS "$ENV{GOROOT}/bin" "$ENV{ProgramFiles}/Go/bin")
    if (NOT BT_LAN_GO_EXECUTABLE)
        message(FATAL_ERROR
                "Go 1.25+ is required to build bt_lan. Add Go to PATH, "
                "or set BT_LAN_EXECUTABLE to a prebuilt Windows x64 binary.")
    endif ()
    get_filename_component(BT_LAN_SOURCE_DIR
            "${CMAKE_CURRENT_LIST_DIR}/../../repos/bt_lan" ABSOLUTE)
    if (NOT EXISTS "${BT_LAN_SOURCE_DIR}/go.mod")
        message(FATAL_ERROR "bt_lan submodule is missing. Run git submodule update --init --recursive")
    endif ()
    file(GLOB_RECURSE BT_LAN_INPUTS CONFIGURE_DEPENDS
            "${BT_LAN_SOURCE_DIR}/cmd/*.go"
            "${BT_LAN_SOURCE_DIR}/internal/*.go"
            "${BT_LAN_SOURCE_DIR}/internal/*.ps1")
    list(APPEND BT_LAN_INPUTS "${BT_LAN_SOURCE_DIR}/go.mod" "${BT_LAN_SOURCE_DIR}/go.sum")
    set(BT_LAN_EXECUTABLE "${CMAKE_CURRENT_BINARY_DIR}/bt_lan/bt_lan.exe")
    add_custom_command(
            OUTPUT "${BT_LAN_EXECUTABLE}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory
                    "${CMAKE_CURRENT_BINARY_DIR}/bt_lan"
            COMMAND "${CMAKE_COMMAND}" -E env
                    "CGO_ENABLED=0" "GOOS=windows" "GOARCH=amd64"
                    "${BT_LAN_GO_EXECUTABLE}" build -trimpath
                    -o "${BT_LAN_EXECUTABLE}" ./cmd/bt_lan
            WORKING_DIRECTORY "${BT_LAN_SOURCE_DIR}"
            DEPENDS ${BT_LAN_INPUTS}
            COMMENT "Building bt_lan"
            VERBATIM)
    add_custom_target(bt_lan_runtime DEPENDS "${BT_LAN_EXECUTABLE}")
    add_dependencies(${BINARY_NAME} bt_lan_runtime)
elseif (NOT EXISTS "${BT_LAN_EXECUTABLE}")
    message(FATAL_ERROR "BT_LAN_EXECUTABLE does not exist: ${BT_LAN_EXECUTABLE}")
endif ()

install(PROGRAMS "${BT_LAN_EXECUTABLE}"
        DESTINATION "${INSTALL_BUNDLE_LIB_DIR}/bt_lan"
        RENAME bt_lan.exe COMPONENT Runtime)
