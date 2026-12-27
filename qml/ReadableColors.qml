import QtQuick
import org.kde.kirigami as Kirigami

QtObject {
    required property color background
    readonly property color positive: readable(Kirigami.Theme.positiveTextColor, background)
    // Match the warning triangle in both light and dark themes.
    readonly property color warning: Kirigami.Theme.neutralTextColor
    readonly property color negative: readable(Kirigami.Theme.negativeTextColor, background)

    function luminance(color) {
        function linear(c) {
            return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.r) + 0.7152 * linear(color.g) + 0.0722 * linear(color.b)
    }

    // On light surfaces, keep the KDE hue and use the brightest shade that
    // still has enough contrast. Leave already legible colors alone.
    function readable(ink, surface, ratio = 4.6) {
        if (surface.hslLightness < 0.5) return ink
        const limit = (luminance(surface) + 0.05) / ratio - 0.05
        if (luminance(ink) <= limit) return ink
        let low = 0, high = 1
        for (let i = 0; i < 8; ++i) {
            const mid = (low + high) / 2
            const shade = Qt.rgba(ink.r * mid, ink.g * mid, ink.b * mid, 1)
            if (luminance(shade) <= limit) low = mid
            else high = mid
        }
        // Match the 8-bit channels used by Qt Quick text and rich text.
        function channel(value) { return Math.floor(255 * value * low) / 255 }
        return Qt.rgba(channel(ink.r), channel(ink.g), channel(ink.b), 1)
    }
}
