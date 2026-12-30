import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Flickable {
    id: map
    // Physical offsets always increase from left to right, including in previews.
    LayoutMirroring.enabled: false
    LayoutMirroring.childrenInherit: true
    required property var app
    required property var outerWheel
    required property var shownParts
    required property var v
    property bool applying: false
    property bool preview: false
    readonly property color accent: app.palette.highlight
    readonly property color accentText: {
        const a = app.ink.luminance(accent) + 0.05
        const t = app.ink.luminance(app.palette.highlightedText) + 0.05
        if (Math.max(a, t) / Math.min(a, t) >= 4.5) return app.palette.highlightedText
        return a > 0.229 ? "black" : "white"
    }

    function tileSummary(part) {
        if (part.free || app.unknownWholeDrive(part)) return app.size(part.size)
        if (!app.partitionLabel(part)) return ""
        return qsTr("%1 %2").arg(app.partitionDescription(part)).arg(app.ltr(app.compactSize(part.size)))
    }

    objectName: "volumeMap"
    opacity: map.applying ? 0.84 : 1
    Layout.fillWidth: true
    Layout.preferredHeight: frame.height + Math.max(11, partitionScroll.gutter)
    readonly property int textGrowth: preview ? 0 : app.textGrowth
    FontMetrics { id: detailMetrics; font.pixelSize: 12 + map.textGrowth }
    FontMetrics { id: titleMetrics; font.bold: true; font.pixelSize: map.app.basePixels + map.textGrowth }
    readonly property int minimumSegment: 102
    readonly property int cornerRadius: 6
    readonly property int frameWidth: 2
    // Reserve enough space for each path and summary before distributing spare width.
    readonly property var minimumWidths: map.shownParts.map(part => {
        const path = part.free ? "" : part.dev || ""
        const textWidth = Math.max(detailMetrics.advanceWidth(path),
                                   detailMetrics.advanceWidth(map.tileSummary(part)))
        // advanceWidth() alone doesn't notify QML when the window changes font size.
        const limit = Math.ceil(160 * detailMetrics.font.pixelSize / 12)
        return Math.max(minimumSegment, Math.min(limit, Math.ceil(textWidth) + 16))
    })
    readonly property int minimumTotal: minimumWidths.reduce((sum, w) => sum + w, 0)
    readonly property bool crowded: minimumTotal + 2 * frameWidth > width
    property string expandedKey: ""
    readonly property string currentKey: map.v.key || ""
    readonly property int expansion: {
        if (!expandedKey || expandedKey !== currentKey) return 0
        const index = map.shownParts.findIndex(part => part.key === expandedKey)
        if (index < 0) return 0
        const target = Math.max(176, titleMetrics.advanceWidth(map.app.partitionTitle(map.v)) + 16,
                                detailMetrics.advanceWidth(map.v.dev || "") + 16)
        const increase = Math.max(0, Math.ceil(Math.min(target, width / 2)) - minimumWidths[index])
        // When the map already fits, use only the space above neighboring tiles' minima.
        return crowded ? increase : Math.min(increase, width - 2 * frameWidth - minimumTotal)
    }
    contentWidth: Math.max(width, minimumTotal + expansion + 2 * frameWidth)
    onCrowdedChanged: if (!crowded) expandedKey = ""
    onCurrentKeyChanged: {
        if (expandedKey !== currentKey) expandedKey = ""
        Qt.callLater(revealCurrent)
    }
    onWidthChanged: Qt.callLater(revealCurrent)
    onContentWidthChanged: Qt.callLater(revealCurrent)
    function reveal(tile) {
        const left = tile.x
        const right = left + tile.width + 2 * frameWidth
        if (left < contentX) contentX = left
        else if (right > contentX + width) contentX = right - width
    }
    function revealCurrent() {
        if (!crowded || !segments.count) return
        strip.forceLayout()
        let selected = null
        for (let i = 0; i < segments.count; ++i) {
            const tile = segments.itemAt(i)
            if (!tile) continue
            if (tile.activeFocus) return reveal(tile)
            if (tile.selected) selected = tile
        }
        if (selected) reveal(selected)
        else contentX = 0
    }
    // Round shared boundaries so reserved disk sectors and rounding never leave gaps.
    readonly property var segmentWidths: {
        const parts = map.shownParts
        const total = parts.reduce((sum, part) => sum + part.size, 0)
        const extra = strip.width - minimumTotal - expansion
        let reserved = 0
        let used = 0
        let previous = 0
        return parts.map((part, i) => {
            reserved += minimumWidths[i]
            if (part.key === expandedKey) reserved += expansion
            used += part.size
            const fraction = total ? used / total : (i + 1) / parts.length
            const end = i === parts.length - 1 ? strip.width
                : reserved + Math.round(extra * fraction)
            const size = end - previous
            previous = end
            return size
        })
    }
    contentHeight: height
    boundsBehavior: Flickable.StopAtBounds
    flickableDirection: Flickable.HorizontalFlick
    clip: true
    ScrollBar.horizontal: PageScrollBar {
        id: partitionScroll
        objectName: "partitionScroll"
        Accessible.name: qsTr("Scroll partitions")
    }
    Kirigami.WheelHandler {
        target: map
        blockTargetWheel: true
        scrollFlickableTarget: true
        filterMouseEvents: false
        onWheel: event => {
            // Hand vertical gestures back to the surrounding Kirigami handler.
            const wheel = map.outerWheel
            const delta = event.angleDelta.y ? event.angleDelta.y / 120 * wheel.verticalStepSize : event.pixelDelta.y
            if (!delta || event.angleDelta.x || event.pixelDelta.x) return
            event.accepted = delta > 0 ? wheel.scrollUp(delta) : wheel.scrollDown(-delta)
        }
    }
    Rectangle {
        id: frame
        objectName: "volumeFrame"
        width: map.contentWidth
        height: 108 + 6 * map.textGrowth
        radius: map.cornerRadius + map.frameWidth
        color: Qt.tint(map.app.palette.window, Qt.alpha(map.app.palette.text, 0.36))
    }
    Row {
        id: strip
        anchors.fill: frame
        anchors.margins: map.frameWidth
        Repeater {
            id: segments
            model: map.shownParts.length
            delegate: AbstractButton {
                id: tile
                objectName: "tile" + index
                readonly property var modelData: map.shownParts[index] || ({})
                required property int index
                readonly property bool selected: map.v.key === modelData.key
                readonly property color ink: map.applying ? map.app.palette.text
                    : selected ? map.accentText : map.preview ? map.app.palette.text : Kirigami.Theme.textColor
                readonly property var filesystem: modelData.cleartext || modelData
                readonly property bool hasStatus: !!(filesystem.mount || filesystem.active)
                readonly property string device: !modelData.free && modelData.dev ? map.app.ltr(modelData.dev) : ""
                readonly property string name: map.app.partitionTitle(modelData)
                readonly property bool first: index === 0
                readonly property bool last: index === map.shownParts.length - 1
                enabled: !map.applying && !map.preview
                width: map.segmentWidths[index] ?? map.minimumSegment
                height: strip.height
                focusPolicy: Qt.StrongFocus
                Accessible.name: [name, partitionSize.text, device,
                    modelData.encrypted ? (modelData.unlocked ? qsTr("Unlocked") : qsTr("Locked")) : ""].filter(Boolean).join(" ")
                Accessible.selected: selected
                onClicked: {
                    map.app.selectVolume(modelData.key)
                    const squeezed = map.crowded || titleLabel.truncated || deviceLabel.truncated
                    map.expandedKey = squeezed && map.expandedKey !== modelData.key ? modelData.key : ""
                    Qt.callLater(map.revealCurrent)
                }
                onActiveFocusChanged: if (activeFocus) map.reveal(tile)
                background: Rectangle {
                    Kirigami.Theme.inherit: false
                    Kirigami.Theme.colorSet: Kirigami.Theme.View
                    topLeftRadius: tile.first ? map.cornerRadius : 0
                    topRightRadius: tile.last ? map.cornerRadius : 0
                    bottomLeftRadius: topLeftRadius
                    bottomRightRadius: topRightRadius
                    color: tile.selected ? map.accent : Kirigami.Theme.backgroundColor
                    border.width: tile.visualFocus ? 2 : tile.hovered ? 1 : 0
                    border.color: Qt.alpha(tile.ink, tile.visualFocus ? 0.85 : 0.45)
                    Rectangle {
                        visible: !tile.first
                        anchors.left: parent.left
                        width: 1
                        height: parent.height
                        color: Qt.alpha(map.app.palette.text, 0.23)
                    }
                    Kirigami.Icon {
                        id: stateIcon
                        objectName: "partitionStatus" + tile.index
                        visible: tile.hasStatus
                        LayoutMirroring.enabled: false
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                        anchors.rightMargin: lockIndicator.visible ? lockIndicator.width + 10 : 5
                        anchors.bottomMargin: 4
                        width: 16
                        height: width
                        isMask: true
                        color: tile.ink
                        source: "media-playback-start"
                    }
                }
                contentItem: ColumnLayout {
                    spacing: 3
                    Item { Layout.fillHeight: true; Layout.preferredHeight: 20 }
                    Label {
                        id: titleLabel
                        opacity: 1
                        objectName: "partitionTitle" + tile.index
                        Layout.fillWidth: true; Layout.leftMargin: 6; Layout.rightMargin: 6
                        text: tile.name; color: tile.ink; font.bold: true; textFormat: Text.PlainText; elide: Text.ElideRight
                        font.pixelSize: titleMetrics.font.pixelSize
                        wrapMode: Text.WordWrap
                        maximumLineCount: partitionSize.visible && (tile.hasStatus || lockIndicator.visible) ? 2 : 3
                        fontSizeMode: Text.Fit
                        minimumPixelSize: detailMetrics.font.pixelSize
                        horizontalAlignment: Text.AlignHCenter
                    }
                    Label {
                        id: partitionSize
                        opacity: 1
                        objectName: "partitionSize" + tile.index
                        visible: !!text
                        Layout.fillWidth: true
                        Layout.leftMargin: 6
                        Layout.rightMargin: 6
                        text: map.tileSummary(tile.modelData)
                        textFormat: Text.PlainText
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        maximumLineCount: 2
                        elide: Text.ElideRight
                        font.pixelSize: detailMetrics.font.pixelSize
                        color: tile.ink
                    }
                    Label {
                        id: deviceLabel
                        objectName: "partitionDetail" + tile.index
                        visible: !!tile.device
                        Layout.fillWidth: true
                        Layout.leftMargin: 6
                        Layout.rightMargin: 6
                        horizontalAlignment: Text.AlignHCenter
                        text: tile.device
                        textFormat: Text.PlainText
                        elide: Text.ElideMiddle
                        font.pixelSize: detailMetrics.font.pixelSize
                        color: tile.ink
                        opacity: tile.selected ? 1 : 0.78
                    }
                    Item {
                        Layout.fillHeight: true
                        Layout.preferredHeight: 20
                        Layout.minimumHeight: lockIndicator.visible ? lockIndicator.height + 6
                            : tile.hasStatus ? stateIcon.height + stateIcon.anchors.bottomMargin : 0
                    }
                }
                PadlockIcon {
                    id: lockIndicator
                    objectName: "partitionLock" + tile.index
                    visible: !!tile.modelData.encrypted
                    unlocked: !!tile.modelData.unlocked
                    color: tile.ink
                    LayoutMirroring.enabled: false
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    anchors.rightMargin: 5
                    anchors.bottomMargin: 3
                }
                ToolTip.visible: hovered
                ToolTip.delay: 600
                ToolTip.text: titleLabel.truncated ? name : modelData.dev || name
            }
        }
    }
}
