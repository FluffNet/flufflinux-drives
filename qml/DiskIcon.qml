import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import QtQuick.Shapes
import org.kde.kirigami as Kirigami

// Adapted from FluffNet/fluffinstall qml/DiskIcon.qml.

Item {
    id: root
    required property var drive
    property bool inDialog: false
    readonly property bool sleeping: !!drive.sleeping
    readonly property int alertLevel: Math.max(drive.healthLevel || 0, drive.temperatureLevel || 0)
    readonly property string alertText: alertLevel === 2 ? qsTr("Critical drive warning")
                                      : alertLevel === 1 ? qsTr("Drive needs attention") : ""
    readonly property string statusText: [sleeping ? qsTr("Drive is in standby") : "", alertText].filter(Boolean).join(", ")
    readonly property color badgeSurface: Qt.tint(palette.window, Qt.alpha(palette.text, 0.045))
    Accessible.role: Accessible.Graphic
    Accessible.name: statusText
    Accessible.ignored: !statusText

    // Dialogs clip the first row at the edges of their scroll view.
    Layout.topMargin: !inDialog ? 0 : sleeping ? (alertLevel ? 14 : 5) : alertLevel ? 2 : 0
    Layout.leftMargin: inDialog && sleeping && alertLevel ? 3 : 0
    Layout.rightMargin: Layout.leftMargin

    readonly property string mediaType: drive.optical ? "optical"
        : drive.file ? "image"
        : drive.backing && drive.backing !== "/" ? "unlocked"
        : drive.mediaType || "hdd"
    readonly property real unit: Math.min(width, height) / 48
    readonly property string themeIconName: ({
        hdd: "drive-harddisk",
        sd: "media-flash-sd-mmc",
        optical: "drive-optical",
        image: "application-x-cd-image",
        unlocked: "folder-decrypted"
    })[mediaType] || ""

    implicitWidth: 48
    implicitHeight: 48

    Kirigami.Icon {
        visible: !!root.themeIconName
        anchors.centerIn: parent
        width: 42 * root.unit
        height: width
        source: root.themeIconName
        fallback: "drive-harddisk"
    }

    // These simple labels stay readable even when a matching theme icon is absent.
    Rectangle {
        objectName: "driveBadge"
        visible: root.mediaType === "ssd" || root.mediaType === "mmc"
        anchors.centerIn: parent
        width: 40 * root.unit
        height: 32 * root.unit
        radius: 3 * root.unit
        color: "#16191d"
        border.width: root.mediaType === "ssd" && Kirigami.Theme.backgroundColor.hslLightness < 0.5 ? 1 : 0
        border.color: "#7f8c8d" // Darker edge of Breeze's drive-harddisk artwork.

        Label {
            anchors.centerIn: parent
            text: root.mediaType === "ssd" ? "SSD" : "MMC"
            color: "white"
            font.pixelSize: Math.round(12 * root.unit)
            font.weight: Font.Bold
        }
    }

    // The USB artwork is embedded so it is identical on every live system.
    Item {
        visible: ["usb", "usb_hdd", "removable"].includes(root.mediaType)
        anchors.centerIn: parent
        width: 48 * root.unit
        height: 48 * root.unit

        Image {
            anchors.fill: parent
            objectName: "usbArtwork"
            source: parent.visible ? Qt.resolvedUrl("../assets/usb-storage.svg") : ""
            // Qt rasterizes SVG images before the design surface is scaled.
            // A high-resolution source stays sharp on 4K and high-DPI output.
            sourceSize.width: 512
            sourceSize.height: 512
            fillMode: Image.PreserveAspectFit
            smooth: true
            mipmap: true
        }

        // Native text matches the SSD/MMC labels and remains crisp when Qt
        // scales the interface, independent of SVG font support.
        Label {
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            anchors.bottomMargin: 3 * root.unit
            text: "USB"
            color: "white"
            font.pixelSize: Math.round(9 * root.unit)
            font.weight: Font.Bold
        }
    }

    Label {
        visible: root.mediaType === "sd"
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        text: "SD"
        color: Kirigami.Theme.textColor
        font.pixelSize: Math.round(8 * root.unit)
        font.weight: Font.Bold
    }

    Rectangle {
        id: alertBadge
        objectName: "driveAlert"
        visible: root.alertLevel > 0
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.topMargin: -2
        anchors.rightMargin: -3
        width: 20
        height: width
        radius: width / 2
        color: root.alertLevel === 2 ? Kirigami.Theme.negativeTextColor : root.badgeSurface
        border.color: root.badgeSurface
        border.width: 2
        Accessible.ignored: true
        Kirigami.Icon {
            anchors.centerIn: parent
            width: root.alertLevel === 2 ? 14 : 20
            height: width
            isMask: true
            source: root.alertLevel === 2 ? "window-close-symbolic" : "dialog-warning-symbolic"
            color: root.alertLevel === 2 ? "white" : Kirigami.Theme.neutralTextColor
        }
        HoverHandler { id: alertHover }
        ToolTip.visible: alertHover.hovered
        ToolTip.delay: 400
        ToolTip.text: root.alertText
    }
    Item {
        objectName: "standbyIcon"
        visible: root.sleeping
        width: alertBadge.width
        height: alertBadge.height
        anchors.top: alertBadge.top
        anchors.topMargin: alertBadge.visible ? -9 : 0
        // Keep one anchor so a live warning change never stretches the badge.
        anchors.right: parent.right
        anchors.rightMargin: alertBadge.visible ? parent.width - width - alertBadge.anchors.rightMargin
                                               : alertBadge.anchors.rightMargin
        // Vector strokes keep the small Zs independent of font hinting and scaling.
        Shape {
            id: sleepMark
            anchors.fill: parent
            preferredRendererType: Shape.CurveRenderer
            readonly property color ink: root.palette.window.hslLightness < 0.5 ? "#569fff" : "#2366c5"
            ShapePath {
                strokeColor: sleepMark.ink
                strokeWidth: 1.9
                fillColor: "transparent"
                capStyle: ShapePath.RoundCap
                joinStyle: ShapePath.RoundJoin
                PathSvg { path: "M 1 2 L 7 1 L 2.5 10 L 8.5 9" }
            }
            ShapePath {
                strokeColor: sleepMark.ink
                strokeWidth: 1.6
                fillColor: "transparent"
                capStyle: ShapePath.RoundCap
                joinStyle: ShapePath.RoundJoin
                PathSvg { path: "M 8.5 7 L 13.5 6 L 10 13.5 L 15 12.5" }
            }
            ShapePath {
                strokeColor: sleepMark.ink
                strokeWidth: 1.4
                fillColor: "transparent"
                capStyle: ShapePath.RoundCap
                joinStyle: ShapePath.RoundJoin
                PathSvg { path: "M 15 11 L 19 10.3 L 16 16.3 L 20 15.6" }
            }
        }
        HoverHandler { id: standbyHover }
        ToolTip.visible: standbyHover.hovered
        ToolTip.delay: 400
        ToolTip.text: qsTr("Drive is in standby")
    }
}
