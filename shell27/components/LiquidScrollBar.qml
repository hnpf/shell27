// LiquidScrollBar — macOS Tahoe / iOS 26 style liquid-glass overlay scroller for any Flickable / ListView / GridView.
// At rest it is a slim pill; on hover/drag it swells into a clear Liquid Glass capsule (sheen, chromatic fringe, specular rim,
// soft shadow) and stretches/jiggles with scroll velocity just like LiquidKnob / LiquidSlider.
// Supports both vertical (default) and horizontal (horizontal: true) orientation.
import QtQuick
import QtQuick.Effects

Item {
    id: sb
    property Flickable flick: null
    property string material: "liquid"     // liquid | frosted | blur | opaque | custom
    property bool dark: true
    property bool alwaysVisible: false
    property bool compact: false
    property bool horizontal: false

    width: horizontal ? undefined : (compact ? 14 : 18)
    height: horizontal ? (compact ? 14 : 18) : undefined
    clip: true

    readonly property real viewLen: flick ? (horizontal ? flick.width : flick.height) : 1
    readonly property real contentLen: flick ? Math.max(horizontal ? flick.contentWidth : flick.contentHeight, 1) : 1
    readonly property real originPos: flick ? (horizontal ? flick.originX : flick.originY) : 0
    readonly property real scrollPos: flick ? (horizontal ? flick.contentX : flick.contentY) : 0
    readonly property real trackLen: horizontal ? width : height

    readonly property real ratio: flick ? Math.min(1, viewLen / contentLen) : 1
    readonly property real thumbLen: Math.max(compact ? 26 : 38, ratio * Math.max(1, trackLen - 8))
    readonly property real travel: Math.max(1, contentLen - viewLen)
    readonly property real frac: flick ? Math.max(0, Math.min(1, (scrollPos - originPos) / travel)) : 0

    visible: flick !== null && flick.visible && ratio < 0.999

    readonly property bool hot: ma.containsMouse || ma.pressed
    property bool awake: false
    opacity: awake || hot ? 1 : (alwaysVisible ? 0.68 : 0)
    Behavior on opacity { NumberAnimation { duration: sb.opacity < 0.5 ? 160 : 380; easing.type: Easing.OutCubic } }
    Timer { id: sleep; interval: 950; onTriggered: sb.awake = false }

    // Velocity-driven stretch & spring jiggle (same physics feel as LiquidSlider)
    property real vel: 0
    property real jig: 0
    property real lastPos: scrollPos
    property real lastT: 0
    Behavior on jig { SpringAnimation { spring: 3.6; damping: 0.24; epsilon: 0.004 } }
    Timer { id: jigIdle; interval: 70; onTriggered: { sb.vel = 0; sb.jig = 0; } }

    onScrollPosChanged: {
        var now = Date.now();
        if (lastT > 0) {
            var dt = Math.max(1, now - lastT);
            var v = (scrollPos - lastPos) / dt;
            vel = vel * 0.5 + v * 0.5;
            jig = Math.max(-1.4, Math.min(1.4, vel * 0.45));
        }
        lastPos = scrollPos;
        lastT = now;
        jigIdle.restart();
    }

    Connections {
        target: sb.flick
        function onContentYChanged() { if (!sb.horizontal) { sb.awake = true; sleep.restart(); } }
        function onContentXChanged() { if (sb.horizontal) { sb.awake = true; sleep.restart(); } }
    }

    // Glass swell on hover / drag (springs slightly like LiquidSlider)
    property real glass: ma.pressed ? 1.0 : (ma.containsMouse ? 0.88 : 0.0)
    Behavior on glass { NumberAnimation { duration: ma.pressed ? 300 : 240; easing.type: Easing.OutBack; easing.overshoot: 1.6 } }
    readonly property bool liquid: material === "liquid" || material === "custom"
    readonly property real lens: material === "opaque" ? 0 : Math.max(0, Math.min(1, glass))

    // Subtle track capsule on hover/drag
    Rectangle {
        anchors.fill: parent
        anchors.margins: 1
        radius: Math.min(width, height) / 2
        opacity: sb.glass * 0.7
        color: sb.dark ? Qt.rgba(1, 1, 1, 0.055) : Qt.rgba(0, 0, 0, 0.04)
        border.width: 1
        border.color: sb.dark ? Qt.rgba(1, 1, 1, 0.09) : Qt.rgba(0, 0, 0, 0.07)
        visible: opacity > 0.01
    }

    // Liquid Glass Capsule Thumb (modeled after LiquidKnob)
    Item {
        id: thumb
        readonly property real restThick: sb.compact ? 4.5 : 6.0
        readonly property real swellThick: sb.compact ? 8.5 : 10.5
        readonly property real thick: restThick + (swellThick - restThick) * Math.max(0, sb.glass)

        x: sb.horizontal
            ? (4 + sb.frac * Math.max(0, sb.width - 8 - sb.thumbLen))
            : (sb.width - thick) / 2
        y: sb.horizontal
            ? (sb.height - thick) / 2
            : (4 + sb.frac * Math.max(0, sb.height - 8 - sb.thumbLen))
        width: sb.horizontal ? sb.thumbLen : thick
        height: sb.horizontal ? thick : sb.thumbLen

        // Stretch along the scroll axis and squish perpendicular when moving fast
        readonly property real stretch: Math.min(1.2, Math.abs(sb.jig))
        transform: Scale {
            origin.x: thumb.width / 2
            origin.y: thumb.height / 2
            xScale: sb.horizontal ? (1 + 0.10 * thumb.stretch) : (1 - 0.08 * thumb.stretch)
            yScale: sb.horizontal ? (1 - 0.08 * thumb.stretch) : (1 + 0.10 * thumb.stretch)
        }

        // Soft drop shadow (lighter as the capsule turns to clear glass)
        Rectangle {
            anchors.fill: body
            anchors.topMargin: 1.5; anchors.bottomMargin: -1.5
            radius: body.radius
            color: Qt.rgba(0, 0, 0, (sb.dark ? 0.34 : 0.20) * (1 - sb.lens * 0.50))
            visible: sb.glass > 0.05
            layer.enabled: visible
            layer.effect: MultiEffect { blurEnabled: true; blurMax: 10; blur: 0.65; autoPaddingEnabled: true }
        }

        // Capsule body: clean uniform glass without inner gradient strip
        Rectangle {
            id: body
            anchors.fill: parent
            radius: Math.min(width, height) / 2
            readonly property real ink: sb.dark ? 1 : 0
            readonly property real restAlpha: sb.dark ? 0.34 : 0.28
            color: sb.liquid
                ? Qt.rgba(ink, ink, ink, restAlpha * (1 - 0.58 * sb.lens))
                : Qt.rgba(ink, ink, ink, restAlpha + 0.16 * sb.glass)
        }

        // Chromatic aberration fringes (same signature red/blue edge split as LiquidKnob)
        Rectangle {
            visible: sb.liquid && sb.lens > 0.02
            opacity: sb.lens * 0.48
            x: sb.horizontal ? 0 : -0.7
            y: sb.horizontal ? -0.7 : 0
            width: parent.width; height: parent.height
            radius: body.radius
            color: "transparent"
            border.width: 1.1
            border.color: Qt.rgba(1, 0.25, 0.3, 0.6)
        }
        Rectangle {
            visible: sb.liquid && sb.lens > 0.02
            opacity: sb.lens * 0.48
            x: sb.horizontal ? 0 : 0.7
            y: sb.horizontal ? 0.7 : 0
            width: parent.width; height: parent.height
            radius: body.radius
            color: "transparent"
            border.width: 1.1
            border.color: Qt.rgba(0.3, 0.55, 1, 0.6)
        }

        // Fine specular rim catching the light
        Rectangle {
            anchors.fill: parent
            radius: body.radius
            color: "transparent"
            border.width: 0.8 + 0.25 * sb.lens
            border.color: sb.dark
                ? Qt.rgba(1, 1, 1, 0.18 + 0.42 * sb.lens)
                : Qt.rgba(1, 1, 1, 0.40 + 0.36 * sb.lens)
        }
    }

    MouseArea {
        id: ma
        anchors.fill: parent
        hoverEnabled: true
        preventStealing: true
        cursorShape: containsMouse || pressed ? Qt.PointingHandCursor : Qt.ArrowCursor
        property real grab: 0

        function scrollTo(pos) {
            if (!sb.flick) return;
            var maxSpan = Math.max(1, sb.trackLen - 8 - sb.thumbLen);
            var f = Math.max(0, Math.min(1, (pos - 4 - grab) / maxSpan));
            if (sb.horizontal) sb.flick.contentX = sb.originPos + f * sb.travel;
            else sb.flick.contentY = sb.originPos + f * sb.travel;
        }

        onPressed: mouse => {
            if (sb.horizontal) {
                grab = (mouse.x >= thumb.x && mouse.x <= thumb.x + thumb.width) ? (mouse.x - thumb.x) : (sb.thumbLen / 2);
                scrollTo(mouse.x);
            } else {
                grab = (mouse.y >= thumb.y && mouse.y <= thumb.y + thumb.height) ? (mouse.y - thumb.y) : (sb.thumbLen / 2);
                scrollTo(mouse.y);
            }
        }
        onPositionChanged: mouse => {
            if (pressed) scrollTo(sb.horizontal ? mouse.x : mouse.y);
        }
        onWheel: wheel => { wheel.accepted = false; }
    }
}
