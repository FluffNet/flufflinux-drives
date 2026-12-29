#pragma once

#include <QApplication>
#include <QLibraryInfo>
#include <QTranslator>
#include "cxx-qt-lib/qcoreapplication.h"

// CXX-Qt exposes QGuiApplication. KDE's native file dialog requires QApplication.
inline std::unique_ptr<QGuiApplication> newWidgetApplication(const QVector<QByteArray> &args)
{
    auto data = std::make_unique<rust::cxxqtlib1::ApplicationArgsData>(args);
    auto app = std::make_unique<QApplication>(data->size(), data->data());
    data.release()->setParent(app.get());
    // Keep the translators alive for the entire QML engine lifetime.
    auto install = [&](const QString &name, const QString &directory) {
        auto *translator = new QTranslator(app.get());
        if (translator->load(QLocale(), name, QStringLiteral("_"), directory))
            app->installTranslator(translator);
    };
    install(QStringLiteral("qtbase"), QLibraryInfo::path(QLibraryInfo::TranslationsPath));
    install(QStringLiteral("drives"), app->applicationDirPath() + QStringLiteral("/../share/flufflinux-drives/translations"));
    return app;
}
