// PasteConflictOverlay — modal conflict prompt for copy/move duplicate items in Finder and Desktop.
import QtQuick
import QtQuick.Controls
import "../scripts/js/Fonts.js" as Fonts

Item {
    id: overlay
    anchors.fill: parent

    property var conflict: null
    property bool darkMode: true
    property string fam: "Open Runde"
    property color accent: "#0A84FF"

    property string resolution: "replace"
    property bool applyAll: false
    property string newName: ""
    property var activeConflict: null
    property bool dropdownOpen: false

    signal resolved(string choice, bool applyAll, string newName)

    readonly property bool isOpen: conflict !== null
    visible: opacity > 0.01
    opacity: isOpen ? 1.0 : 0.0
    Behavior on opacity { NumberAnimation { duration: 200; easing.type: Easing.OutCubic } }

    readonly property color surfaceBg: darkMode ? "#252529" : "#F6F6F8"
    readonly property color cardBg: darkMode ? Qt.rgba(1, 1, 1, 0.055) : Qt.rgba(0, 0, 0, 0.038)
    readonly property color inputBg: darkMode ? "#1B1B1E" : "#FFFFFF"
    readonly property color pillBg: darkMode ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.055)
    readonly property color pillHoverBg: darkMode ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.095)
    readonly property color lineCol: darkMode ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.12)
    readonly property color textPrimary: darkMode ? "#FFFFFF" : "#1D1D1F"
    readonly property color textMuted: darkMode ? Qt.rgba(1, 1, 1, 0.58) : Qt.rgba(0, 0, 0, 0.54)

    readonly property var actionOptions: (activeConflict && activeConflict.mergeAllowed)
        ? [
            { id: "replace", label: "Replace existing item" },
            { id: "merge", label: "Merge folders" },
            { id: "keepBoth", label: "Keep both with a new name" },
            { id: "skip", label: "Skip this item" }
        ]
        : [
            { id: "replace", label: "Replace existing item" },
            { id: "keepBoth", label: "Keep both with a new name" },
            { id: "skip", label: "Skip this item" }
        ]

    readonly property string selectedLabel: {
        for (var i = 0; i < actionOptions.length; i++) {
            if (actionOptions[i].id === resolution) return actionOptions[i].label;
        }
        return actionOptions.length > 0 ? actionOptions[0].label : "";
    }

    onConflictChanged: {
        dropdownOpen = false;
        if (conflict) {
            activeConflict = conflict;
            resolution = conflict.mergeAllowed ? "merge" : "replace";
            applyAll = false;
            newName = (conflict.sourceInfo && conflict.sourceInfo.name) || "";
        }
    }

    onResolutionChanged: {
        if (resolution === "keepBoth" && isOpen) {
            if (!newName && activeConflict && activeConflict.sourceInfo)
                newName = activeConflict.sourceInfo.name || "";
            nameField.forceActiveFocus();
            nameField.selectAll();
        }
    }

    function skip() {
        if (!conflict) return;
        dropdownOpen = false;
        resolved("skip", applyAll, "");
    }

    function submit() {
        if (!conflict) return;
        if (resolution === "keepBoth" && newName.trim() === "") return;
        dropdownOpen = false;
        resolved(resolution, applyAll, newName.trim());
    }

    function fmtSize(bytes) {
        var b = Number(bytes || 0);
        if (b < 1024) return b + " B";
        var units = ["KB", "MB", "GB", "TB"];
        var u = -1;
        do {
            b /= 1024;
            u++;
        } while (b >= 1024 && u < units.length - 1);
        return (b >= 10 || u === 0 ? Math.round(b) : b.toFixed(1)) + " " + units[u];
    }

    // Backdrop scrim
    Rectangle {
        anchors.fill: parent
        color: Qt.rgba(0, 0, 0, overlay.darkMode ? 0.52 : 0.38)
        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            hoverEnabled: true
            onClicked: overlay.dropdownOpen = false
        }
    }

    // Dialog card
    Rectangle {
        id: card
        anchors.centerIn: parent
        width: Math.min(420, parent.width - 28)
        height: conflictCol.implicitHeight + 36
        Behavior on height { NumberAnimation { duration: 220; easing.type: Easing.OutCubic } }
        radius: 16
        color: overlay.surfaceBg
        border.width: 1
        border.color: overlay.darkMode ? Qt.rgba(1, 1, 1, 0.16) : Qt.rgba(0, 0, 0, 0.14)

        scale: overlay.isOpen ? 1.0 : 0.86
        Behavior on scale { NumberAnimation { duration: 280; easing.type: Easing.OutBack; easing.overshoot: 1.35 } }
        transform: Translate {
            y: overlay.isOpen ? 0 : 20
            Behavior on y { NumberAnimation { duration: 260; easing.type: Easing.OutCubic } }
        }

        MouseArea {
            anchors.fill: parent
            acceptedButtons: Qt.AllButtons
            onClicked: overlay.dropdownOpen = false
        }

        // Click-away layer inside card when dropdown is open
        MouseArea {
            anchors.fill: parent
            z: 15
            visible: overlay.dropdownOpen
            enabled: overlay.dropdownOpen
            acceptedButtons: Qt.AllButtons
            onPressed: overlay.dropdownOpen = false
        }

        Column {
            id: conflictCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: 18
            spacing: 12
            z: 20

            // Header
            Row {
                width: parent.width
                spacing: 12

                Rectangle {
                    width: 36; height: 36; radius: 10
                    anchors.verticalCenter: parent.verticalCenter
                    color: Qt.rgba(overlay.accent.r, overlay.accent.g, overlay.accent.b, overlay.darkMode ? 0.18 : 0.12)
                    border.width: 1
                    border.color: Qt.rgba(overlay.accent.r, overlay.accent.g, overlay.accent.b, 0.28)
                    WGlyph {
                        anchors.centerIn: parent
                        width: 17; height: 17
                        kind: (overlay.activeConflict && overlay.activeConflict.destinationInfo && overlay.activeConflict.destinationInfo.isDir) ? "folder" : "doc"
                        color: overlay.accent
                    }
                }

                Column {
                    width: parent.width - 48
                    spacing: 2
                    anchors.verticalCenter: parent.verticalCenter
                    Text {
                        width: parent.width
                        text: overlay.activeConflict ? (overlay.activeConflict.mode === "move" ? "Move Conflict" : "Copy Conflict") : ""
                        color: overlay.textPrimary
                        font.family: Fonts.forWeight(Font.Bold, overlay.fam)
                        font.pixelSize: 15
                        font.weight: Font.Bold
                    }
                    Text {
                        width: parent.width
                        text: overlay.activeConflict && overlay.activeConflict.destinationInfo
                            ? ("\"" + (overlay.activeConflict.destinationInfo.name || "") + "\" already exists at the destination.")
                            : ""
                        color: overlay.textMuted
                        font.family: overlay.fam
                        font.pixelSize: 12
                        wrapMode: Text.Wrap
                        maximumLineCount: 2
                        elide: Text.ElideMiddle
                    }
                }
            }

            // Incoming vs Existing comparison cards
            Row {
                width: parent.width
                spacing: 8
                Repeater {
                    model: [
                        { id: "source", title: "Incoming", isIncoming: true, data: overlay.activeConflict && overlay.activeConflict.sourceInfo ? overlay.activeConflict.sourceInfo : ({}) },
                        { id: "destination", title: "Existing", isIncoming: false, data: overlay.activeConflict && overlay.activeConflict.destinationInfo ? overlay.activeConflict.destinationInfo : ({}) }
                    ]
                    delegate: Rectangle {
                        required property var modelData
                        width: (conflictCol.width - 8) / 2
                        height: cardCol.implicitHeight + 18
                        radius: 10
                        color: overlay.cardBg
                        border.width: 1
                        border.color: overlay.lineCol

                        Column {
                            id: cardCol
                            anchors.left: parent.left
                            anchors.right: parent.right
                            anchors.top: parent.top
                            anchors.margins: 9
                            spacing: 4

                            Item {
                                width: parent.width
                                height: 18
                                Rectangle {
                                    width: badgeTxt.implicitWidth + 10
                                    height: 17
                                    radius: 5
                                    anchors.verticalCenter: parent.verticalCenter
                                    color: modelData.isIncoming
                                        ? Qt.rgba(overlay.accent.r, overlay.accent.g, overlay.accent.b, overlay.darkMode ? 0.22 : 0.13)
                                        : overlay.pillBg
                                    Text {
                                        id: badgeTxt
                                        anchors.centerIn: parent
                                        text: modelData.title
                                        color: modelData.isIncoming ? overlay.accent : overlay.textMuted
                                        font.family: Fonts.forWeight(Font.DemiBold, overlay.fam)
                                        font.pixelSize: 10
                                        font.weight: Font.DemiBold
                                    }
                                }
                                WGlyph {
                                    anchors.right: parent.right
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: 12; height: 12
                                    kind: modelData.data.isDir ? "folder" : "doc"
                                    color: overlay.textMuted
                                }
                            }

                            Text {
                                width: parent.width
                                text: modelData.data.name || ""
                                color: overlay.textPrimary
                                font.family: Fonts.forWeight(Font.DemiBold, overlay.fam)
                                font.pixelSize: 12
                                font.weight: Font.DemiBold
                                elide: Text.ElideMiddle
                                maximumLineCount: 1
                            }
                            Text {
                                width: parent.width
                                text: (modelData.data.isDir ? "Folder" : "File") + "  ·  " + overlay.fmtSize(modelData.data.size)
                                color: overlay.textMuted
                                font.family: overlay.fam
                                font.pixelSize: 11
                                elide: Text.ElideRight
                            }
                            Text {
                                width: parent.width
                                text: modelData.data.modified
                                    ? Qt.formatDateTime(new Date(Number(modelData.data.modified) * 1000), "d MMM yyyy, HH:mm")
                                    : "—"
                                color: overlay.textMuted
                                font.family: overlay.fam
                                font.pixelSize: 10
                                elide: Text.ElideRight
                            }
                        }
                    }
                }
            }

            // Text differences preview
            Rectangle {
                visible: overlay.activeConflict && overlay.activeConflict.differences && overlay.activeConflict.differences.kind === "text"
                width: parent.width
                height: Math.min(112, diffText.implicitHeight + 16)
                radius: 8
                color: overlay.inputBg
                border.width: 1
                border.color: overlay.lineCol
                clip: true
                Text {
                    id: diffText
                    anchors.fill: parent
                    anchors.margins: 8
                    text: overlay.activeConflict && overlay.activeConflict.differences && overlay.activeConflict.differences.lines
                        ? overlay.activeConflict.differences.lines.join("\n")
                        : ""
                    color: overlay.textPrimary
                    font.family: "monospace"
                    font.pixelSize: 10
                    wrapMode: Text.Wrap
                    elide: Text.ElideRight
                    maximumLineCount: 8
                }
            }

            // Folder differences summary
            Rectangle {
                visible: overlay.activeConflict && overlay.activeConflict.differences && overlay.activeConflict.differences.kind === "folder"
                width: parent.width
                height: folderDiffTxt.implicitHeight + 14
                radius: 8
                color: overlay.cardBg
                border.width: 1
                border.color: overlay.lineCol
                Text {
                    id: folderDiffTxt
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    anchors.margins: 9
                    text: {
                        var d = overlay.activeConflict ? overlay.activeConflict.differences : null;
                        if (!d || d.kind !== "folder") return "";
                        var onlyIn = d.onlyIncoming ? d.onlyIncoming.length : 0;
                        var onlyEx = d.onlyExisting ? d.onlyExisting.length : 0;
                        var both = d.inBoth ? d.inBoth.length : 0;
                        return "Folder differences: " + onlyIn + " incoming-only, " + onlyEx + " existing-only, " + both + " matching names"
                            + (both ? "\nConflicting: " + d.inBoth.slice(0, 6).join(", ") : "");
                    }
                    color: overlay.textMuted
                    font.family: overlay.fam
                    font.pixelSize: 11
                    wrapMode: Text.Wrap
                }
            }

            // Custom styled Action dropdown
            Item {
                width: parent.width
                height: actionLabel.implicitHeight + 5 + actionBtn.height
                z: 30

                Text {
                    id: actionLabel
                    text: "Action"
                    color: overlay.textMuted
                    font.family: Fonts.forWeight(Font.DemiBold, overlay.fam)
                    font.pixelSize: 11
                    font.weight: Font.DemiBold
                }

                Rectangle {
                    id: actionBtn
                    anchors.top: actionLabel.bottom
                    anchors.topMargin: 5
                    width: parent.width
                    height: 36
                    radius: 9
                    color: overlay.dropdownOpen || actionMa.containsMouse ? overlay.pillHoverBg : overlay.pillBg
                    border.width: overlay.dropdownOpen ? 1.5 : 1
                    border.color: overlay.dropdownOpen
                        ? overlay.accent
                        : (actionMa.containsMouse
                            ? (overlay.darkMode ? Qt.rgba(1, 1, 1, 0.24) : Qt.rgba(0, 0, 0, 0.22))
                            : overlay.lineCol)
                    scale: actionMa.pressed ? 0.99 : 1.0
                    Behavior on color { ColorAnimation { duration: 120 } }
                    Behavior on border.color { ColorAnimation { duration: 120 } }
                    Behavior on scale { NumberAnimation { duration: 100; easing.type: Easing.OutCubic } }

                    Text {
                        anchors.left: parent.left
                        anchors.leftMargin: 12
                        anchors.right: chevronCanvas.left
                        anchors.rightMargin: 8
                        anchors.verticalCenter: parent.verticalCenter
                        text: overlay.selectedLabel
                        color: overlay.textPrimary
                        font.family: Fonts.forWeight(Font.Medium, overlay.fam)
                        font.pixelSize: 12
                        font.weight: Font.Medium
                        elide: Text.ElideRight
                    }

                    Canvas {
                        id: chevronCanvas
                        anchors.right: parent.right
                        anchors.rightMargin: 12
                        anchors.verticalCenter: parent.verticalCenter
                        width: 10; height: 6
                        rotation: overlay.dropdownOpen ? 180 : 0
                        Behavior on rotation { NumberAnimation { duration: 180; easing.type: Easing.OutCubic } }
                        onPaint: {
                            var ctx = getContext("2d");
                            ctx.clearRect(0, 0, width, height);
                            ctx.strokeStyle = overlay.textMuted.toString();
                            ctx.lineWidth = 1.6;
                            ctx.lineCap = "round";
                            ctx.lineJoin = "round";
                            ctx.beginPath();
                            ctx.moveTo(1.5, 1.5);
                            ctx.lineTo(width / 2, height - 1.5);
                            ctx.lineTo(width - 1.5, 1.5);
                            ctx.stroke();
                        }
                        Connections {
                            target: overlay
                            function onDarkModeChanged() { chevronCanvas.requestPaint(); }
                        }
                    }

                    MouseArea {
                        id: actionMa
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: overlay.dropdownOpen = !overlay.dropdownOpen
                    }
                }

                // Custom animated dropdown menu
                Rectangle {
                    id: dropdownMenu
                    anchors.top: actionBtn.bottom
                    anchors.topMargin: 5
                    width: parent.width
                    height: dropdownCol.implicitHeight + 10
                    z: 40
                    radius: 11
                    color: overlay.darkMode ? "#2C2C32" : "#FFFFFF"
                    border.width: 1
                    border.color: overlay.darkMode ? Qt.rgba(1, 1, 1, 0.18) : Qt.rgba(0, 0, 0, 0.15)

                    visible: opacity > 0.01
                    opacity: overlay.dropdownOpen ? 1.0 : 0.0
                    scale: overlay.dropdownOpen ? 1.0 : 0.94
                    transformOrigin: Item.Top
                    Behavior on opacity { NumberAnimation { duration: 150; easing.type: Easing.OutCubic } }
                    Behavior on scale { NumberAnimation { duration: 180; easing.type: Easing.OutBack; easing.overshoot: 1.15 } }

                    // Subtle shadow
                    Rectangle {
                        anchors.fill: parent
                        anchors.topMargin: 4
                        anchors.bottomMargin: -4
                        radius: parent.radius
                        color: Qt.rgba(0, 0, 0, overlay.darkMode ? 0.35 : 0.14)
                        z: -1
                    }

                    MouseArea { anchors.fill: parent; acceptedButtons: Qt.AllButtons }

                    Column {
                        id: dropdownCol
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.top: parent.top
                        anchors.margins: 5
                        spacing: 2

                        Repeater {
                            model: overlay.actionOptions
                            delegate: Rectangle {
                                required property var modelData
                                readonly property bool isSel: overlay.resolution === modelData.id
                                width: dropdownCol.width
                                height: 32
                                radius: 7
                                color: optMa.containsMouse
                                    ? Qt.rgba(overlay.accent.r, overlay.accent.g, overlay.accent.b, overlay.darkMode ? 0.24 : 0.14)
                                    : (isSel ? overlay.pillBg : "transparent")
                                Behavior on color { ColorAnimation { duration: 90 } }

                                Text {
                                    anchors.left: parent.left
                                    anchors.leftMargin: 10
                                    anchors.right: checkMark.left
                                    anchors.rightMargin: 8
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: modelData.label
                                    color: overlay.textPrimary
                                    font.family: Fonts.forWeight(isSel ? Font.DemiBold : Font.Normal, overlay.fam)
                                    font.weight: isSel ? Font.DemiBold : Font.Normal
                                    font.pixelSize: 12
                                    elide: Text.ElideRight
                                }

                                Text {
                                    id: checkMark
                                    visible: isSel
                                    anchors.right: parent.right
                                    anchors.rightMargin: 10
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: "✓"
                                    color: overlay.accent
                                    font.pixelSize: 12
                                    font.weight: Font.Bold
                                }

                                MouseArea {
                                    id: optMa
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: {
                                        overlay.resolution = modelData.id;
                                        overlay.dropdownOpen = false;
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // Keep both new name input (animated expand/collapse)
            Item {
                width: parent.width
                height: overlay.resolution === "keepBoth" ? 36 : 0
                opacity: overlay.resolution === "keepBoth" ? 1.0 : 0.0
                clip: true
                Behavior on height { NumberAnimation { duration: 200; easing.type: Easing.OutCubic } }
                Behavior on opacity { NumberAnimation { duration: 160 } }

                TextField {
                    id: nameField
                    anchors.fill: parent
                    enabled: overlay.resolution === "keepBoth"
                    text: overlay.newName
                    placeholderText: "New destination name"
                    leftPadding: 11
                    rightPadding: 11
                    verticalAlignment: TextInput.AlignVCenter
                    color: overlay.textPrimary
                    placeholderTextColor: overlay.textMuted
                    selectionColor: overlay.accent
                    selectedTextColor: "white"
                    font.family: overlay.fam
                    font.pixelSize: 12
                    background: Rectangle {
                        color: overlay.inputBg
                        radius: 9
                        border.width: nameField.activeFocus ? 1.5 : 1
                        border.color: nameField.activeFocus ? overlay.accent : overlay.lineCol
                        Behavior on border.color { ColorAnimation { duration: 120 } }
                    }
                    onTextChanged: overlay.newName = text
                    onAccepted: overlay.submit()
                    Keys.onEscapePressed: overlay.skip()
                }
            }

            // Apply to all conflicts toggle row
            Rectangle {
                width: parent.width
                height: 38
                radius: 9
                color: applyAllMa.containsMouse ? overlay.pillHoverBg : overlay.cardBg
                border.width: 1
                border.color: overlay.lineCol
                Behavior on color { ColorAnimation { duration: 110 } }

                Text {
                    anchors.left: parent.left
                    anchors.leftMargin: 12
                    anchors.right: switchTrack.left
                    anchors.rightMargin: 10
                    anchors.verticalCenter: parent.verticalCenter
                    text: "Apply this choice to all conflicts"
                    color: overlay.textPrimary
                    font.family: overlay.fam
                    font.pixelSize: 12
                    elide: Text.ElideRight
                }

                // Animated pill toggle switch
                Rectangle {
                    id: switchTrack
                    anchors.right: parent.right
                    anchors.rightMargin: 10
                    anchors.verticalCenter: parent.verticalCenter
                    width: 38
                    height: 22
                    radius: 11
                    color: overlay.applyAll
                        ? overlay.accent
                        : (overlay.darkMode ? Qt.rgba(1, 1, 1, 0.22) : Qt.rgba(0, 0, 0, 0.18))
                    Behavior on color { ColorAnimation { duration: 180; easing.type: Easing.OutCubic } }

                    Rectangle {
                        id: switchKnob
                        y: 2
                        width: applyAllMa.pressed ? 21 : 18
                        height: 18
                        radius: 9
                        x: overlay.applyAll ? (switchTrack.width - width - 2) : 2
                        color: "#FFFFFF"
                        Behavior on x { NumberAnimation { duration: 220; easing.type: Easing.OutBack; easing.overshoot: 1.15 } }
                        Behavior on width { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }
                    }
                }

                MouseArea {
                    id: applyAllMa
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: overlay.applyAll = !overlay.applyAll
                }
            }

            // Action buttons
            Row {
                anchors.right: parent.right
                spacing: 8

                Rectangle {
                    width: 78; height: 32; radius: 8
                    color: skipMa.containsMouse ? overlay.pillHoverBg : overlay.pillBg
                    border.width: 1
                    border.color: overlay.lineCol
                    scale: skipMa.pressed ? 0.96 : 1.0
                    Behavior on color { ColorAnimation { duration: 100 } }
                    Behavior on scale { NumberAnimation { duration: 100; easing.type: Easing.OutCubic } }

                    Text {
                        anchors.centerIn: parent
                        text: "Skip"
                        color: overlay.textPrimary
                        font.family: overlay.fam
                        font.pixelSize: 12
                    }
                    MouseArea {
                        id: skipMa
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: overlay.skip()
                    }
                }

                Rectangle {
                    readonly property bool canContinue: overlay.resolution !== "keepBoth" || overlay.newName.trim() !== ""
                    width: 96; height: 32; radius: 8
                    color: canContinue ? overlay.accent : overlay.pillBg
                    opacity: canContinue ? (contMa.containsMouse ? 0.90 : 1.0) : 0.45
                    scale: (canContinue && contMa.pressed) ? 0.96 : 1.0
                    Behavior on opacity { NumberAnimation { duration: 110 } }
                    Behavior on scale { NumberAnimation { duration: 100; easing.type: Easing.OutCubic } }

                    Text {
                        anchors.centerIn: parent
                        text: "Continue"
                        color: parent.canContinue ? "white" : overlay.textMuted
                        font.family: Fonts.forWeight(Font.DemiBold, overlay.fam)
                        font.pixelSize: 12
                        font.weight: Font.DemiBold
                    }
                    MouseArea {
                        id: contMa
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: parent.canContinue ? Qt.PointingHandCursor : Qt.ArrowCursor
                        onClicked: overlay.submit()
                    }
                }
            }
        }
    }
}
