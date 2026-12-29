#![recursion_limit = "256"]
mod backend;
mod locale;
mod storage;
use cxx_qt_lib::{QByteArray, QGuiApplication, QQmlApplicationEngine, QQuickStyle, QUrl, QVector};
use std::os::unix::ffi::OsStrExt;

#[cxx::bridge]
mod qt {
    unsafe extern "C++" {
        include!("cxx-qt-lib/qguiapplication.h");
        include!("cxx-qt-lib/core/qvector/qvector_QByteArray.h");
        include!("src/application.h");
        type QGuiApplication = cxx_qt_lib::QGuiApplication;
        type QVector_QByteArray = cxx_qt_lib::QVector<cxx_qt_lib::QByteArray>;
        #[rust_name = "new_widget_application"]
        fn newWidgetApplication(
            args: &QVector_QByteArray,
            catalog: &QString,
            rtl: bool,
        ) -> UniquePtr<QGuiApplication>;

        include!("cxx-qt-lib/qstring.h");
        include!("src/window_icon.h");
        type QString = cxx_qt_lib::QString;
        #[rust_name = "set_window_icon"]
        fn setWindowIconFromTheme(name: &QString, size: i32);
    }
}

const APP_NAME: &str = "Drives";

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
        println!("{APP_NAME} {VERSION}");
        return;
    }
    QGuiApplication::set_desktop_file_name(&"com.flufflinux.drives".into());
    let mut args = QVector::<QByteArray>::default();
    for arg in std::env::args_os() {
        args.append(QByteArray::from(arg.as_bytes()));
    }
    let language = locale::desktop();
    let mut app = qt::new_widget_application(&args, &language.catalog.into(), language.rtl);
    // An explicit Qt display name would be appended to "Drives - <model>".
    app.pin_mut().set_application_name(&APP_NAME.into());
    app.pin_mut().set_organization_name(&"FluffNet LLC".into());
    // Use the full-color device artwork even in small title bars.
    qt::set_window_icon(&"drive-harddisk".into(), 64);
    app.pin_mut().set_application_version(&VERSION.into());
    QQuickStyle::set_style(&"org.kde.desktop".into());
    let mut engine = QQmlApplicationEngine::new();
    engine.as_mut().unwrap().load(&QUrl::from(
        "qrc:/qt/qml/com/flufflinux/drives/qml/Main.qml",
    ));
    app.as_mut().unwrap().exec();
}
