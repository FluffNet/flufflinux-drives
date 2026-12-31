use cxx_qt_build::{CxxQtBuilder, QmlModule};
fn main() {
    println!("cargo:rerun-if-changed=src/application.h");
    println!("cargo:rerun-if-changed=src/window_icon.h");
    let mut module = QmlModule::new("com.flufflinux.drives");
    for name in [
        "Main",
        "Workspace",
        "ReadableColors",
        "ActionButton",
        "Facts",
        "PageScrollBar",
        "PopupScrollBar",
        "DriveComboBox",
        "PaneScroll",
        "DriveView",
        "DriveProgressBar",
        "PartitionMap",
        "DriveDialog",
        "DriveSettings",
        "DiskIcon",
        "PadlockIcon",
        "PasswordEntry",
        "Operations",
        "PartitionMetadata",
        "MountOptions",
        "OperationDialog",
        "EncryptionDialog",
        "ReportDialog",
        "BenchmarkDialog",
        "BenchmarkGraph",
    ] {
        module = module.qml_file(format!("qml/{name}.qml"));
    }
    CxxQtBuilder::new_qml_module(module)
        .qt_module("Widgets")
        .qrc_resources(["assets/usb-storage.svg", "assets/drive-harddisk.svg"])
        .files(["src/backend.rs", "src/main.rs"])
        .build();
}
