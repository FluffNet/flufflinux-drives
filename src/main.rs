#![recursion_limit = "256"]
mod backend;
mod storage;
use cxx_qt_lib::{QGuiApplication, QQmlApplicationEngine, QQuickStyle, QUrl};

// Cargo requires a patch number. Fluff Linux displays year.month-release.
const VERSION: &str = concat!(
    env!("CARGO_PKG_VERSION_MAJOR"),
    ".",
    env!("CARGO_PKG_VERSION_MINOR"),
    "-",
    env!("CARGO_PKG_VERSION_PRE")
);

fn main() {
    if std::env::args_os()
        .nth(1)
        .is_some_and(|arg| arg == "--version" || arg == "-V")
    {
        println!("Fluff Linux Drives {VERSION}");
        return;
    }
    QGuiApplication::set_desktop_file_name(&"com.flufflinux.drives".into());
    let mut app = QGuiApplication::new();
    app.pin_mut().set_application_version(&VERSION.into());
    QQuickStyle::set_style(&"org.kde.desktop".into());
    let mut engine = QQmlApplicationEngine::new();
    engine.as_mut().unwrap().load(&QUrl::from(
        "qrc:/qt/qml/com/flufflinux/drives/qml/Main.qml",
    ));
    app.as_mut().unwrap().exec();
}
