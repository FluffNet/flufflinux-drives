#pragma once

#include <QApplication>
#include "cxx-qt-lib/qcoreapplication.h"

// CXX-Qt exposes QGuiApplication. KDE's native file dialog requires QApplication.
inline std::unique_ptr<QGuiApplication> newWidgetApplication(const QVector<QByteArray> &args)
{
    auto data = std::make_unique<rust::cxxqtlib1::ApplicationArgsData>(args);
    auto app = std::make_unique<QApplication>(data->size(), data->data());
    data.release()->setParent(app.get());
    return app;
}
