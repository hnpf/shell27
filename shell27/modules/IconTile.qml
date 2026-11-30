import QtQuick
import QtQuick.Effects

Item {
    id: tile

    property string source: ""
    property bool active: true
    property real iconScale: 1.0
    property real corner: 0.245
    property real power: 2.0
    property real edge: 2.0
    property real rim: 1.0
    property bool tint: false
    property real tintStrength: 0.0
    property color tintColor: "white"
    property bool pressed: false

    readonly property real renderSize: 128
    readonly property real outputScale: width / renderSize
    readonly property real artSize: Math.max(1, Math.round(renderSize * iconScale))
    readonly property real tileSize: artSize - 2 * Math.round(artSize * 0.04) + 2
    readonly property vector4d radii: Qt.vector4d(corner, corner, corner, corner)

    function refreshTextures() {
        if (!active) return;
        fillTex.scheduleUpdate();
        artTex.scheduleUpdate();
    }
    onActiveChanged: if (active) Qt.callLater(refreshTextures)
    onSourceChanged: Qt.callLater(refreshTextures)
    onTintChanged: Qt.callLater(refreshTextures)
    onTintStrengthChanged: Qt.callLater(refreshTextures)
    onTintColorChanged: Qt.callLater(refreshTextures)
    onPressedChanged: Qt.callLater(refreshTextures)
    onIconScaleChanged: Qt.callLater(refreshTextures)
    Component.onCompleted: Qt.callLater(refreshTextures)

    Item {
        id: backing
        width: tile.renderSize
        height: tile.renderSize
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        transformOrigin: Item.Bottom
        scale: tile.outputScale
        visible: tile.active

        Image {
            id: img
            width: tile.artSize
            height: width
            anchors.horizontalCenter: parent.horizontalCenter
            anchors.bottom: parent.bottom
            visible: false
            source: tile.active ? tile.source : ""
            sourceSize: Qt.size(192, 192)
            fillMode: Image.PreserveAspectFit
            smooth: true
            mipmap: true
            onStatusChanged: if (status === Image.Ready) tile.refreshTextures()
        }

        IconClass {
            id: iconClass
            source: tile.active ? img.source.toString() : ""
            corner: tile.corner
            power: tile.power
        }

        MultiEffect {
            id: artFx
            visible: tile.active
            source: img
            anchors.fill: img
            saturation: tile.tint ? -0.75 * tile.tintStrength : 0.0
            colorization: tile.tint ? tile.tintStrength : 0.0
            brightness: (tile.pressed ? -0.3 : 0.0) + (tile.tint ? 0.14 * tile.tintStrength : 0.0)
            contrast: tile.tint ? 0.04 * tile.tintStrength : 0.0
            colorizationColor: tile.tintColor
        }

        Rectangle {
            id: tileFill
            anchors.centerIn: img
            width: tile.tileSize
            height: width
            color: iconClass.dom
            visible: false
            layer.enabled: true
        }

        MultiEffect {
            id: fillFx
            visible: tile.active
            source: tileFill
            width: tileFill.width
            height: width
            saturation: tile.tint ? -0.75 * tile.tintStrength : 0.0
            colorization: tile.tint ? tile.tintStrength : 0.0
            brightness: (tile.pressed ? -0.3 : 0.0) + (tile.tint ? 0.14 * tile.tintStrength : 0.0)
            contrast: tile.tint ? 0.04 * tile.tintStrength : 0.0
            colorizationColor: tile.tintColor
        }

        ShaderEffectSource {
            id: fillTex
            sourceItem: fillFx
            hideSource: true
            live: false
            visible: false
        }

        ShaderEffectSource {
            id: artTex
            sourceItem: artFx
            hideSource: true
            live: false
            smooth: true
            mipmap: true
            visible: false
        }

        Connections {
            target: iconClass
            function onDomChanged() { tile.refreshTextures(); }
        }

        ShaderEffect {
            visible: tile.active
            anchors.centerIn: img
            width: tile.tileSize
            height: width
            z: 0
            property variant source: fillTex
            property vector2d itemSize: Qt.vector2d(width, height)
            property real power: tile.power
            property real box: 1.0
            property real soft: tile.edge
            property vector4d radii: tile.radii
            fragmentShader: Qt.resolvedUrl("../shaders/iconclip.frag.qsb")
        }

        ShaderEffect {
            visible: tile.active
            anchors.fill: img
            z: 1
            scale: ((iconClass.proper || iconClass.square) ? tile.tileSize / img.width : 0.82 * iconClass.fit) / norm
            property variant source: artTex
            property vector2d itemSize: Qt.vector2d(width, height)
            property real power: tile.power
            property real norm: iconClass.art >= 0.8 ? iconClass.art : (iconClass.proper ? 0.88 : 1.0)
            property real box: (iconClass.proper || iconClass.square) ? norm : 2.0
            property real soft: tile.edge
            property real fillCorner: iconClass.proper ? 1.0 : 0.0
            property vector4d radii: tile.radii
            fragmentShader: Qt.resolvedUrl("../shaders/iconclip.frag.qsb")
        }

        ShaderEffect {
            visible: tile.active
            anchors.centerIn: img
            width: tile.tileSize
            height: width
            z: 2
            property vector2d itemSize: Qt.vector2d(width, height)
            property real power: tile.power
            property vector4d radii: tile.radii
            property real strength: tile.rim
            property real soft: tile.edge
            fragmentShader: Qt.resolvedUrl("../shaders/iconrim.frag.qsb")
        }
    }
}