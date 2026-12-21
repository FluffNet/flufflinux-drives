#![recursion_limit = "256"]
mod backend;
mod storage;
use cxx_qt_lib::{QGuiApplication, QQmlApplicationEngine, QQuickStyle, QUrl};
fn main() {
    QGuiApplication::set_desktop_file_name(&"com.flufflinux.drives".into());
    let mut app = QGuiApplication::new();
    QQuickStyle::set_style(&"org.kde.desktop".into());
    let mut engine = QQmlApplicationEngine::new();
    engine.as_mut().unwrap().load(&QUrl::from(
        "qrc:/qt/qml/com/flufflinux/drives/qml/Main.qml",
    ));
    app.as_mut().unwrap().exec();
}
