#pragma once

#include <QGuiApplication>
#include <QIcon>

inline void setWindowIconFromTheme(const QString &name, int size)
{
    QGuiApplication::setWindowIcon(QIcon(QIcon::fromTheme(name).pixmap(size, size)));
}
