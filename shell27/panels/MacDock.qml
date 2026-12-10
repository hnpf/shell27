// macdock v2 — a macOS-style dock for Hyprland, built on Quickshell. vSuol
//
// Part of the combined macbar + macdock shell (see shell.qml). Keep this file, MacBar.qml, shell.qml and
// the shaders/ directory together in ~/.config/quickshell/macbar/ and run:  qs -c macbar
// Pins are saved to ~/.config/macdock/pinned.json once you use "Keep in Dock".
//
// Settings are saved to ~/.config/macdock/settings.json (right-click the dock → Dock Preferences…).
// The settings window is frameless and always opens floating + centred: the shell registers the Hyprland window rule for it
// itself (registerSettingsRule below), so nothing has to be added to the Hyprland config.
//
// Dock style (Dock Preferences → Appearance):
//   Normal Blur         – the original translucent tint; blur comes from the Hyprland layer rule below.
//   Apple Liquid Glass  – real-time refraction shader (shaders/liquidglass.frag). It is compiled
//                         with `qsb` (package qt6-shadertools) on first use and cached in ~/.config/macdock/.
//                         The backdrop it refracts is the wallpaper + the live windows behind the Dock;
//                         set "wallpaperPath" in settings.json if the wallpaper isn't auto-detected.
//
// Hyprland (Lua) layer rule for the glass:
//   hl.layer_rule({ name = "macdock", match = { namespace = "macdock" },
//                   blur = true, ignore_alpha = 0.2, no_anim = true })

import QtQuick
import "../apps"
import "../components"
import "../desktop"
import "../effects"
import "../widgets"
import QtQuick.Effects
import QtQuick.Controls
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Services.Pipewire
import Quickshell.Services.UPower
import "../scripts/js/I18n.js" as I18n
import "../modules"
import "../scripts/js/Fonts.js" as Fonts

Scope {
    id: root
    // shared helpers from shell.qml (shared menu-bar state, wallpaper lookup)
    property var hub: null
    readonly property var siriBackend: hub ? hub.aiSettings : null
    property bool dockEnabled: true
    property bool dockClosing: false
    onDockEnabledChanged: {
        if (dockEnabled) {
            dockExitTimer.stop();
            dockClosing = false;
        } else if (settingsReady) {
            dockClosing = true;
            dockExitTimer.restart();
        }
    }
    Timer { id: dockExitTimer; interval: 340; onTriggered: root.dockClosing = false }
    property bool settingsEnabled: true
    property bool desktopIcons: true
    property bool desktopTrash: false
    property int desktopIconSize: 48
    property string desktopDoubleClickAction: "lock"
    property string desktopDoubleClickCommand: ""
    property bool desktopWidgetsVisible: true
    property var bar: hub ? hub.bar : null
    Connections {
        target: root.bar
        function onDarkModeChanged() {
            if (root.darkMode !== root.bar.darkMode) root.darkMode = root.bar.darkMode;
        }
        function onAppearanceModeChanged() {
            if (root.appearanceMode !== root.bar.appearanceMode) root.appearanceMode = root.bar.appearanceMode;
        }
    }
    property string userName: Quickshell.env("USER") || ""
    // Displays: main display + resolution / refresh, with a macOS-style "keep or revert" safety net
    property var displays: ({ primary: "", modes: {} })
    property var monList: []
    property string pendingOut: ""                            // a mode change waiting for "Keep"
    property string pendingPrev: ""
    property int revertLeft: 0
    FileView {
        id: dispFile
        path: Quickshell.env("HOME") + "/.config/shell27/displays.json"
        printErrors: false
        onLoaded: { try { root.displays = JSON.parse(text()); } catch (e) {} root.applySavedModes(); }
    }
    function saveDisplays() { dispFile.setText(JSON.stringify(root.displays, null, 2)); }
    function refreshMons() { if (!monListProc.running) monListProc.running = true; }
    Process {
        id: monListProc
        command: ["hyprctl", "-j", "monitors"]
        stdout: StdioCollector { onStreamFinished: { try { root.monList = JSON.parse(text); } catch (e) {} } }
    }
    function modeOf(m) { return m.width + "x" + m.height + "@" + Number(m.refreshRate).toFixed(2); }
    function applyMode(out, mode) {
        var m = null;
        for (var i = 0; i < monList.length; i++) if (monList[i].name === out) m = monList[i];
        var pos = m ? (m.x + "x" + m.y) : "auto", sc = m ? m.scale : 1;
        Quickshell.execDetached(["hyprctl", "eval", "hl.monitor({ output = \"" + out + "\", mode = \"" + mode + "\", position = \"" + pos + "\", scale = " + sc + " })"]);
        monRefreshSoon.restart();
    }
    Timer { id: monRefreshSoon; interval: 700; onTriggered: root.refreshMons() }
    // change a monitor's mode; it reverts by itself after 15 s unless kept
    function tryMode(out, mode) {
        var m = null;
        for (var i = 0; i < monList.length; i++) if (monList[i].name === out) m = monList[i];
        if (!m) return;
        if (pendingOut === "") pendingPrev = modeOf(m);
        pendingOut = out;
        applyMode(out, mode);
        pendingMode = mode;
        revertLeft = 15;
        revertTimer.restart();
    }
    property string pendingMode: ""
    Timer {
        id: revertTimer; interval: 1000; repeat: true
        onTriggered: { root.revertLeft--; if (root.revertLeft <= 0) root.revertMode(); }
    }
    function keepMode() {
        revertTimer.stop();
        var d = displays, mm = {}; for (var k in d.modes) mm[k] = d.modes[k];
        mm[pendingOut] = pendingMode;
        displays = { primary: d.primary || "", modes: mm };
        saveDisplays();
        pendingOut = ""; pendingMode = "";
    }
    function revertMode() {
        revertTimer.stop();
        if (pendingOut !== "" && pendingPrev !== "") applyMode(pendingOut, pendingPrev);
        pendingOut = ""; pendingMode = "";
    }
    function applySavedModes() {
        var mm = displays.modes || {};
        for (var k in mm) Quickshell.execDetached(["hyprctl", "eval", "hl.monitor({ output = \"" + k + "\", mode = \"" + mm[k] + "\", position = \"auto\", scale = 1 })"]);
        if (displays.primary) root.monitorPrimary = displays.primary;
        refreshMons();
    }
    property string monitorPrimary: ""
    function setPrimary(name) {
        var d = displays;
        displays = { primary: name, modes: d.modes || {} };
        saveDisplays();
        monitorPrimary = name;
        root.monitor = name;                                         // the Dock lives on the main display
    }
    Process {
        running: true
        command: ["sh", "-c", "n=$(getent passwd \"$USER\" | cut -d: -f5 | cut -d, -f1); printf '%s' \"${n:-$USER}\""]
        stdout: StdioCollector { onStreamFinished: if (text.trim() !== "") root.userName = text.trim() }
    }
    readonly property bool captureCut: hub ? hub.captureCut : false
    readonly property bool glassHold: hub ? hub.glassHold : false          // windows opening / closing: the glass's live captures pause, source stays attached
    readonly property bool previewHold: hub ? hub.previewHold : false
    readonly property bool captureHold: hub ? hub.captureHold : false     // windows opening / closing: the dock PREVIEW capture stops (source released 0.5 s later); the glass is not affected
    // appearance values shared by Dock and Menu Bar
    function setLook(k, v) { root[k] = v; if (bar) bar[k] = v; }
    function setGlassBlend(v) {
        var blend = Math.max(0, Math.min(1, Number(v)));
        setLook("glassBlur", Math.round(2 + blend * 38));
        setLook("glassLiquid", Math.round((2.3 - blend * 1.65) * 100) / 100);
    }
    readonly property real glassBlendValue: Math.max(0, Math.min(1,
        (((glassBlur - 2) / 38) + ((2.3 - glassLiquid) / 1.65)) / 2))
    readonly property real previewControlShade: 0.12 + 0.10 * glassBlendValue

    // Appearance: the Menu Bar resolves "auto" (light by day, dark by night) and keeps both windows in step
    function setAppearance(mode) {
        if (["light", "dark", "auto"].indexOf(mode) < 0) return;
        appearanceMode = mode;
        if (mode === "auto") {
            var h = new Date().getHours();
            darkMode = bar && bar.autoIsDark ? bar.autoIsDark() : (h < 7 || h >= 19);
        } else darkMode = mode === "dark";
        // Update this window first so its palette reacts immediately, then keep the Menu Bar in sync.
        if (bar && bar.setAppearance) {
            bar.setAppearance(mode);
            appearanceMode = mode;
            darkMode = bar.darkMode;
        }
    }

    // ───────────── CONFIG ───────────── Lachowski
    property string monitor: ""          // "" = every monitor, or e.g. "DP-1"
    property bool screenTimeEnabled: false
    property var screenTimeData: ({ date: "", totalSeconds: 0, categories: {}, apps: {}, hourlySeconds: [] })
    property string screenTimeCurrentAppKey: ""
    property string screenTimeCurrentAppName: ""
    property string screenTimeLastSampleAppId: ""
    property string screenTimeLastSampleAppName: ""
    property double screenTimeLastSampleMs: 0
    property bool screenTimeReady: false
    readonly property string screenTimeDataPath: configDir + "/screentime.json"
    property var screenTimePreferences: ({ categories: [], schedules: [] })
    readonly property string screenTimePreferencesPath: configDir + "/screentime-settings.json"
    function screenTimeDefaultPreferences() {
        return {
            categories: [
                { name: "Entertainment", limitMinutes: 90 },
                { name: "Games", limitMinutes: 45 },
                { name: "Social Media", limitMinutes: 65 }
            ],
            schedules: [
                { name: "School Hours", start: "08:00", end: "15:00", days: "Mon-Fri", enabled: false },
                { name: "Bedtime", start: "22:00", end: "07:00", days: "Mon-Fri", enabled: true }
            ]
        };
    }
    function saveScreenTimePreferences() {
        screenTimePreferencesStore.setText(JSON.stringify(root.screenTimePreferences, null, 2));
    }
    function screenTimeSaveCategory(name, limitMinutes, keywords, index) {
        var prefs = root.screenTimePreferences;
        var categories = (prefs.categories || []).slice();
        var cleanName = String(name || "").trim();
        var cleanKeywords = String(keywords || "").trim();
        var limit = Math.max(1, Math.min(1440, Math.round(Number(limitMinutes) || 0)));
        if (!cleanName) return false;
        for (var i = 0; i < categories.length; i++)
            if (i !== index && categories[i].name.toLowerCase() === cleanName.toLowerCase()) return false;
        var entry = { name: cleanName, limitMinutes: limit, keywords: cleanKeywords };
        if (index >= 0 && index < categories.length) categories[index] = entry;
        else categories.push(entry);
        root.screenTimePreferences = { categories: categories, schedules: (prefs.schedules || []).slice() };
        root.saveScreenTimePreferences();
        return true;
    }
    function screenTimeRemoveCategory(index) {
        var prefs = root.screenTimePreferences;
        var categories = (prefs.categories || []).slice();
        if (index < 0 || index >= categories.length) return;
        categories.splice(index, 1);
        root.screenTimePreferences = { categories: categories, schedules: (prefs.schedules || []).slice() };
        root.saveScreenTimePreferences();
    }
    function screenTimeSaveSchedule(name, start, end, days, enabled, index) {
        var prefs = root.screenTimePreferences;
        var schedules = (prefs.schedules || []).slice();
        var cleanName = String(name || "").trim();
        if (!cleanName || !/^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(start) || !/^([01][0-9]|2[0-3]):[0-5][0-9]$/.test(end)) return false;
        var entry = { name: cleanName, start: start, end: end, days: String(days || "Every day").trim() || "Every day", enabled: !!enabled };
        if (index >= 0 && index < schedules.length) schedules[index] = entry;
        else schedules.push(entry);
        root.screenTimePreferences = { categories: (prefs.categories || []).slice(), schedules: schedules };
        root.saveScreenTimePreferences();
        return true;
    }
    function screenTimeSetScheduleEnabled(index, enabled) {
        var prefs = root.screenTimePreferences;
        var schedules = (prefs.schedules || []).slice();
        if (index < 0 || index >= schedules.length) return;
        var item = Object.assign({}, schedules[index]);
        item.enabled = !!enabled;
        schedules[index] = item;
        root.screenTimePreferences = { categories: (prefs.categories || []).slice(), schedules: schedules };
        root.saveScreenTimePreferences();
    }
    function screenTimeRemoveSchedule(index) {
        var prefs = root.screenTimePreferences;
        var schedules = (prefs.schedules || []).slice();
        if (index < 0 || index >= schedules.length) return;
        schedules.splice(index, 1);
        root.screenTimePreferences = { categories: (prefs.categories || []).slice(), schedules: schedules };
        root.saveScreenTimePreferences();
    }
    FileView {
        id: screenTimePreferencesStore
        path: root.screenTimePreferencesPath
        printErrors: false
        onLoaded: {
            try {
                var prefs = JSON.parse(text());
                var defaults = root.screenTimeDefaultPreferences();
                root.screenTimePreferences = {
                    categories: Array.isArray(prefs.categories) ? prefs.categories : defaults.categories,
                    schedules: Array.isArray(prefs.schedules) ? prefs.schedules : defaults.schedules
                };
            } catch (err) {
                root.screenTimePreferences = root.screenTimeDefaultPreferences();
                root.saveScreenTimePreferences();
            }
        }
        onLoadFailed: {
            root.screenTimePreferences = root.screenTimeDefaultPreferences();
            root.saveScreenTimePreferences();
        }
    }
    function screenTimeFormatSeconds(value) {
        var s = Math.max(0, Number(value) || 0);
        var h = Math.floor(s / 3600);
        var m = Math.floor((s % 3600) / 60);
        if (h > 0) return h + "h " + m + "m";
        if (m > 0) return m + "m";
        return Number(s.toFixed(2)) + "s";
    }
    function screenTimeDateKey(date) {
        var d = date || new Date();
        return d.getFullYear() + "-" + ("0" + (d.getMonth() + 1)).slice(-2) + "-" + ("0" + d.getDate()).slice(-2);
    }
    function screenTimeDefaultData() {
        return { date: root.screenTimeDateKey(), totalSeconds: 0, categories: { "Games": 0, "Entertainment": 0, "Social Media": 0, "Productivity": 0, "Utilities": 0, "Other": 0 }, apps: {}, hourlySeconds: Array(24).fill(0) };
    }
    function screenTimeCategoryTotal(categoryName) {
        var d = root.screenTimeData;
        if (!d || !d.categories) return 0;
        return Number(d.categories[categoryName]) || 0;
    }
    function screenTimeChartSeries() {
        var d = root.screenTimeData;
        if (!d || !Array.isArray(d.hourlySeconds)) return Array(24).fill(0);
        var arr = d.hourlySeconds.slice(0, 24);
        while (arr.length < 24) arr.push(0);
        return arr.map(function(value) { return Number(value) || 0; });
    }
    function screenTimeWidgetCategories() {
        var d = root.screenTimeData;
        var totals = d && d.categories ? d.categories : {};
        var configured = root.screenTimePreferences && root.screenTimePreferences.categories ? root.screenTimePreferences.categories : [];
        var out = [], seen = {};
        for (var i = 0; i < configured.length; i++) {
            var name = configured[i].name;
            out.push({ name: name, seconds: Number(totals[name]) || 0 });
            seen[name] = true;
        }
        var trackedNames = Object.keys(totals);
        for (var j = 0; j < trackedNames.length; j++) {
            var trackedName = trackedNames[j];
            if (!seen[trackedName]) out.push({ name: trackedName, seconds: Number(totals[trackedName]) || 0 });
        }
        out.sort(function(a, b) { return b.seconds - a.seconds; });
        return out.slice(0, 3);
    }
    function screenTimeTopApps() {
        var apps = root.screenTimeData && root.screenTimeData.apps ? root.screenTimeData.apps : {};
        var keys = Object.keys(apps), out = [];
        for (var i = 0; i < keys.length; i++) {
            var app = apps[keys[i]];
            if (app) out.push({ name: app.name || keys[i], seconds: Number(app.seconds) || 0 });
        }
        out.sort(function(a, b) { return b.seconds - a.seconds; });
        return out.slice(0, 3);
    }
    function screenTimeKeyOf(appId, appName) {
        var s = String(appId || appName || "unknown").trim().toLowerCase();
        s = s.replace(/[^a-z0-9]+/g, "-");
        return (s || "unknown").replace(/^-+|-+$/g, "");
    }
    function screenTimeCategoryOf(appId, appName) {
        var text = (appId || "") + " " + (appName || "");
        text = text.toLowerCase();
        var categories = root.screenTimePreferences && root.screenTimePreferences.categories ? root.screenTimePreferences.categories : [];
        for (var i = 0; i < categories.length; i++) {
            var terms = String(categories[i].keywords || "").toLowerCase().split(",");
            for (var j = 0; j < terms.length; j++) {
                var term = terms[j].trim();
                if (term && text.indexOf(term) >= 0) return categories[i].name;
            }
        }
        if (/(steam|minecraft|roblox|fortnite|league|csgo|osu|brawl|game|epic|curse|gog)/.test(text)) return "Games";
        if (/(tiktok|instagram|facebook|reddit|twitter|x\.com|discord|telegram|whatsapp|snapchat|signal)/.test(text)) return "Social Media";
        if (/(youtube|netflix|spotify|hulu|twitch|prime|plex|disney|vlc|mpv|movie|stream)/.test(text)) return "Entertainment";
        if (/(code|vscode|editor|slack|obsidian|notion|docs|office|libreoffice|terminal|git|browser|firefox|chromium|chrome)/.test(text)) return "Productivity";
        if (/(settings|system|file|nautilus|dolphin|thunar|launcher|update|monitor|clock|battery|calculator|terminal|desktop)/.test(text)) return "Utilities";
        return "Other";
    }
    function screenTimeEnsureData() {
        var d = root.screenTimeData;
        if (!d || typeof d !== "object") d = root.screenTimeDefaultData();
        if (!d.date) d.date = root.screenTimeDateKey();
        if (!d.categories || typeof d.categories !== "object") d.categories = root.screenTimeDefaultData().categories;
        if (!d.apps || typeof d.apps !== "object") d.apps = {};
        if (!Array.isArray(d.hourlySeconds)) d.hourlySeconds = Array(24).fill(0);
        while (d.hourlySeconds.length < 24) d.hourlySeconds.push(0);
        d.hourlySeconds = d.hourlySeconds.slice(0, 24).map(function(value) { return Number(value) || 0; });
        if (d.date !== root.screenTimeDateKey()) {
            d = root.screenTimeDefaultData();
        }
        root.screenTimeData = d;
    }
    function screenTimeAddUsage(appId, appName, seconds) {
        if (!root.screenTimeEnabled || !Number.isFinite(seconds) || seconds <= 0) return;
        root.screenTimeEnsureData();
        var d = root.screenTimeData;
        var day = root.screenTimeDateKey();
        if (d.date !== day) {
            d = root.screenTimeDefaultData();
            d.date = day;
        }
        var key = root.screenTimeKeyOf(appId, appName);
        var name = appName || appId || "Unknown app";
        var cat = root.screenTimeCategoryOf(appId, appName);
        var hourly = d.hourlySeconds || (d.hourlySeconds = Array(24).fill(0));
        var hour = new Date().getHours();
        d.totalSeconds = (Number(d.totalSeconds) || 0) + seconds;
        d.categories[cat] = (Number(d.categories[cat]) || 0) + seconds;
        hourly[hour] = (Number(hourly[hour]) || 0) + seconds;
        if (!d.apps[key]) d.apps[key] = { key: key, name: name, category: cat, seconds: 0 };
        d.apps[key].name = name;
        d.apps[key].category = cat;
        d.apps[key].seconds = (Number(d.apps[key].seconds) || 0) + seconds;
        root.screenTimeData = Object.assign({}, d);
        screenTimeStore.setText(JSON.stringify(root.screenTimeData, null, 2));
    }
    function screenTimeRecordSample(active) {
        var now = Date.now();
        if (root.screenTimeLastSampleMs > 0 && root.screenTimeLastSampleAppId) {
            var elapsed = Math.min(20000, Math.max(0, now - root.screenTimeLastSampleMs)) / 1000;
            root.screenTimeAddUsage(root.screenTimeLastSampleAppId, root.screenTimeLastSampleAppName, elapsed);
        }
        var appId = active ? String(active.app_id || active.class || active.initialClass || "") : "";
        var appName = active ? String(active.title || active.initialTitle || appId) : "";
        if (!appId && !appName) {
            root.screenTimeLastSampleMs = 0;
            root.screenTimeLastSampleAppId = "";
            root.screenTimeLastSampleAppName = "";
            root.screenTimeCurrentAppKey = "";
            root.screenTimeCurrentAppName = "";
            return;
        }
        root.screenTimeCurrentAppKey = root.screenTimeKeyOf(appId, appName);
        root.screenTimeCurrentAppName = appName;
        root.screenTimeLastSampleAppId = appId || appName;
        root.screenTimeLastSampleAppName = appName || appId;
        root.screenTimeLastSampleMs = now;
    }
    onScreenTimeEnabledChanged: {
        if (screenTimeEnabled) {
            screenTimeEnsureData();
            screenTimeLastSampleMs = 0;
            screenTimeLastSampleAppId = "";
            screenTimePollTimer.restart();
            if (screenTimeProbe.running) screenTimeProbe.running = false;
            screenTimeProbe.running = true;
        } else {
            screenTimePollTimer.stop();
            screenTimeLastSampleMs = 0;
            screenTimeLastSampleAppId = "";
            screenTimeLastSampleAppName = "";
            screenTimeCurrentAppKey = "";
            screenTimeCurrentAppName = "";
        }
    }
    Timer {
        id: screenTimePollTimer
        interval: 10000
        repeat: true
        onTriggered: {
            if (!root.screenTimeEnabled) { stop(); return; }
            screenTimeProbe.running = false;
            screenTimeProbe.running = true;
        }
    }
    Process {
        id: screenTimeProbe
        running: false
        command: ["hyprctl", "-j", "activewindow"]
        stdout: StdioCollector {
            onStreamFinished: {
                if (root.screenTimeEnabled && text && text.trim() !== "") {
                    try {
                        var active = JSON.parse(text);
                        root.screenTimeRecordSample(active);
                    } catch (err) {
                        // ignore invalid data while the compositor is busy or a window is transient
                    }
                }
                screenTimeProbe.running = false;
            }
        }
    }
    FileView {
        id: screenTimeStore
        path: root.screenTimeDataPath
        printErrors: false
        onLoaded: {
            try {
                var obj = JSON.parse(text());
                root.screenTimeData = obj && typeof obj === "object" ? obj : root.screenTimeDefaultData();
            } catch (err) {
                root.screenTimeData = root.screenTimeDefaultData();
            }
            root.screenTimeEnsureData();
            root.screenTimeReady = true;
            if (root.screenTimeEnabled) screenTimePollTimer.restart();
        }
        onLoadFailed: {
            root.screenTimeData = root.screenTimeDefaultData();
            root.screenTimeReady = true;
            if (root.screenTimeEnabled) screenTimePollTimer.restart();
        }
    }
    property int iconSize: 52
    property real magnification: 1.7     // peak icon scale
    property int spacing: 6
    property int hPad: 10
    property int topPad: 8
    property int bottomPad: 9            // room under icons (running dots live here)
    property int cornerRadius: 18
    readonly property real uiS: bar ? bar.uiScale : 1      // UI scale (Settings → Menu Bar): Settings / About windows follow it
    property int margin: 6
    property bool darkMode: true
    // the dock keeps one fixed look (dark): switching the system between Light and Dark does not change its colours
    readonly property bool dockDark: true
    property string appearanceMode: "dark"      // light | dark | auto (kept in step with the Menu Bar, see setAppearance)
    property string screenCornerMode: "always"   // always | disabled | windowed
    property string dockStyle: "blur"   // "blur" = Normal Blur, "liquid" = Apple Liquid Glass
    // Liquid Glass tuning (settings.json): rim = edge highlight, grain = noise, liquid = refraction depth
    property real glassRim: 0.45
    property real glassGrain: 0.03
    property real glassLiquid: 1.48
    // The Dock's own real-time switch (Dock Preferences -> Appearance). It used to follow the Menu Bar's "Real-time glass" toggle, which is OFF by
    // default, so the Dock glass was a 15 fps, pause-while-windows-open snapshot unless that was found and switched on.
    property bool glassLive: true
    readonly property bool glassRT: glassLive
    property real glassBlur: 21           // Liquid Glass backdrop blur radius, px (settings slider)
    property bool glassControlsSplit: false
    readonly property real dockBlurBoost: 8    // extra px of blur added on top of glassBlur for the Dock glass only
    property bool glassDebug: false       // settings.json only: draw the raw Liquid Glass backdrop texture
    property string wallpaperPath: ""    // optional override for the wallpaper the Liquid Glass refracts
    property real glassOpacity: 0.42     // 0 = fully clear; below the layerrule's ignore_alpha (0.2) the blur turns off
    // "smart"  = hide while a non-floating window is open on that monitor's workspace
    // "always" = always auto-hide, "never" = always visible and reserves space
    property string hideMode: "smart"
    property bool showTrash: true
    property string fontFamily: "Inter"       // installed by the dependency set
    readonly property string boldFontFamily: hub && hub.boldFontFamily ? hub.boldFontFamily : "Open Runde Semibold"
    // Open Runde uses its bundled Semibold face; other families use their native weight mapping.
    function fontForWeight(weight, regularFamily) { return (Number(weight) >= Font.DemiBold && regularFamily === "Open Runde") ? boldFontFamily : regularFamily; }
    onFontFamilyChanged: if (fontFamily === "Noto Sans") fontFamily = "Inter"
    property bool magnificationEnabled: true
    property bool showLabels: true       // hover tooltips
    property bool showIndicators: true   // dots under running apps
    property bool iconTile: true
    property real iconRim: 1.0
    property real iconEdge: 2.0
    property real iconScale: 1.0
    property string iconShape: "rounded"
    property real iconCorner: 0.245
    readonly property real iconPower: iconShape === "squircle" ? 5.0 : 2.0
    readonly property vector4d iconRadii: Qt.vector4d(iconCorner, iconCorner, iconCorner, iconCorner)
    property bool showRunningApps: true   // icons for running apps that aren't pinned. might want it off for pinned-only Dock.
    onShowRunningAppsChanged: rebuild()
    property bool bounceOnLaunch: true
    property bool showThumbs: true       // open windows get a live preview cell next to the Trash
    property bool windowCapture: true    // live window capture for those previews (off: the cells show the app icon, nothing is captured). Liquid Glass is not affected
    property int hideDelay: 450          // ms before the dock hides after the pointer leaves
    readonly property var accentChoices: [
        { name: "Blue",     c: "#0a84ff" }, { name: "Purple", c: "#bf5af2" },
        { name: "Pink",     c: "#ff375f" }, { name: "Red",    c: "#ff453a" },
        { name: "Orange",   c: "#ff9f0a" }, { name: "Yellow", c: "#ffd60a" },
        { name: "Green",    c: "#30d158" }, { name: "Graphite", c: "#8e8e93" }
    ]
    property color accent: "#0A84FF"     // menu highlight (macOS blue)
    property string textHighlightMode: "automatic"
    readonly property color textHighlightColor: textHighlightMode === "accent" ? accent : "#0A84FF"
    // Dock icon tint: every icon is re-coloured with one colour (works with any icon pack)
    property bool iconTint: false
    property string iconTintColor: "#0a84ff"
    property real iconTintStrength: 1.0
    readonly property var tintChoices: [
        { name: "Blue",     c: "#0a84ff" }, { name: "Purple", c: "#bf5af2" }, { name: "Pink",  c: "#ff375f" },
        { name: "Red",      c: "#ff453a" }, { name: "Orange", c: "#ff9f0a" }, { name: "Yellow", c: "#ffd60a" },
        { name: "Green",    c: "#30d158" }, { name: "Teal",   c: "#40c8e0" }, { name: "Graphite", c: "#8e8e93" },
        { name: "White",    c: "#ffffff" }, { name: "Black",  c: "#1c1c1e" }
    ]
    readonly property var defaultPinned: [
        "org.gnome.Nautilus", "org.kde.dolphin", "thunar",
        "firefox", "zen", "chromium", "google-chrome",
        "kitty", "com.mitchellh.ghostty", "Alacritty", "foot",
        "code", "discord", "spotify", "steam", "obsidian"
    ]   // used until you change pins from the dock; unknown ids are skipped
    readonly property string settingsAppKey: "system-settings"
    readonly property string settingsPinId: "__settings"
    property var pinned: defaultPinned
    // ──────────────────────────────────

    // ═════════════════════════════════════════════════════════════════
    //  SETTINGS UI  —  macOS "System Settings" look
    //  (inline components; they receive the palette through `t`)
    // ═════════════════════════════════════════════════════════════════

    // Rounded, inset group box (the white/grey "card" in System Settings)
    component SCard: Rectangle {
        id: card
        required property var t
        default property alias content: col.data
        width: parent ? parent.width : 0
        height: col.implicitHeight
        radius: 22
        color: t.card
        border.width: 1
        border.color: t.cardBorder
        Column { id: col; width: parent.width }
    }

    // One row inside a card: title (+ subtitle) on the left, control on the right
    component SRow: Item {
        id: r
        required property var t
        property string title: ""
        property string subtitle: ""
        property string detail: ""
        property url iconSource: ""
        default property alias control: slot.data
        width: parent ? parent.width : 0
        height: Math.max(44, textCol.height + 22, slot.height + 20)
        Behavior on height { NumberAnimation { duration: 210; easing.type: Easing.OutCubic } }

        Rectangle {
            visible: r.y > 0.5
            x: 14
            width: parent.width - 14
            height: 1
            color: r.t.sep
        }
        Image {
            id: ic
            visible: r.iconSource != ""
            source: r.iconSource
            x: 14
            width: 28; height: 28
            anchors.verticalCenter: parent.verticalCenter
            sourceSize: Qt.size(64, 64)
            fillMode: Image.PreserveAspectFit
            smooth: true
            mipmap: true
        }
        Column {
            id: textCol
            x: ic.visible ? 54 : 14
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(0, r.width - x - slot.width - 28)
            spacing: 2
            Text {
                width: parent.width
                text: r.title
                elide: Text.ElideRight
                color: r.t.text
                font.family: root.fontForWeight(Font.Normal, r.t.fam)
                font.pixelSize: 13
            }
            Text {
                visible: r.subtitle !== ""
                width: parent.width
                text: r.subtitle
                wrapMode: Text.WordWrap
                color: r.t.text2
                font.family: root.fontForWeight(Font.Normal, r.t.fam)
                font.pixelSize: 12
            }
            Text {
                visible: r.detail !== ""
                width: parent.width
                text: r.detail
                wrapMode: Text.WordWrap
                color: r.t.text2
                opacity: visible ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: 150; easing.type: Easing.OutCubic } }
                font.family: root.fontForWeight(Font.Normal, r.t.fam)
                font.pixelSize: 11
            }
        }
        Item {
            id: slot
            anchors.right: parent.right
            anchors.rightMargin: 14
            anchors.verticalCenter: parent.verticalCenter
            width: childrenRect.width
            height: childrenRect.height
        }
    }

    // Section header / footnote text
    component SLabel: Text {
        required property var t
        property bool header: false
        width: parent ? parent.width : 0
        leftPadding: 4
        topPadding: header ? 8 : 0
        wrapMode: Text.WordWrap
        color: t.text2
        font.family: root.fontForWeight((header ? Font.DemiBold : Font.Normal), t.fam)
        font.pixelSize: header ? 12 : 12
        font.weight: header ? Font.DemiBold : Font.Normal
    }

    // macOS toggle switch: capsule knob, draggable, fluid slide, the knob turns into Liquid Glass while held (see GlassSwitch.qml)
    component SSwitch: GlassSwitch {
        required property var t
        accentColor: "#30D158"
        offColor: t.switchOff
        knobColor: t.dark ? "#DCDDDA" : "white"
        dark: t.dark
        baseColor: t.dark ? "#2B2B2D" : "#FFFFFF"
        glass: root.settingsGlass
        shaderUrl: root.glassShaderUrl
        glassLiquid: root.glassLiquid
        glassRim: root.glassRim
        glassGrain: root.glassGrain
        glassTint: root.glassOpacity
        borderTint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
        onGlassFailed: root.glassState = "failed"
    }

    // slider: identical to the Control Center sliders (thin bar, knob on hover, Liquid Glass knob while held; see GlassSlider.qml)
    component SSlider: GlassSlider {
        required property var t
        fg: t.text
        fillColor: t.accent
        knobColor: "white"
        knobSize: 1.2
        pressGrow: 0.8
        trackColor: t.track
        labelColor: t.text2
        fontFamily: t.fam
        dark: t.dark
        baseColor: t.dark ? "#2B2B2D" : "#FFFFFF"
        glass: root.settingsGlass
        shaderUrl: root.glassShaderUrl
        glassLiquid: root.glassLiquid
        glassRim: root.glassRim
        glassGrain: root.glassGrain
        glassTint: root.glassOpacity
        borderTint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
        onGlassFailed: root.glassState = "failed"

        // "Reset to default": every settings slider can name its default (resetValue, in the slider's own from..to units).
        // The link shows under the track only while the value differs from it; clicking it sends the default through moved().
        property var resetValue: undefined
        readonly property bool canReset: resetValue !== undefined && Math.abs(value - Number(resetValue)) > Math.max(1e-6, Math.abs(to - from) * 0.004)
        height: (leftLabel !== "" || rightLabel !== "" || resetValue !== undefined) ? 40 : 22
        Text {
            id: resetLink
            visible: parent.resetValue !== undefined
            opacity: parent.canReset ? 1 : 0
            Behavior on opacity { NumberAnimation { duration: 150 } }
            x: (parent.width - width) / 2
            y: 25
            text: I18n.tr("Reset to default")
            color: parent.t.accent
            font.family: parent.t.fam
            font.pixelSize: 11
            MouseArea {
                anchors.fill: parent; anchors.margins: -5
                enabled: parent.parent.canReset
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                    var slider = parent.parent;
                    slider.moved(Number(slider.resetValue));
                    slider.released();
                }
            }
        }
    }

    // macOS segmented control: capsule track, dividers between the options, and a marker that turns into Liquid Glass while it
    // slides to the chosen option (see GlassSegmented.qml)
    component SSegmented: GlassSegmented {
        required property var t
        segWidth: 72
        dark: t.dark
        textColor: t.text
        fontFamily: t.fam
        fontSize: 12
        trackColor: t.ctrl
        pillColor: t.ctrlSel
        baseColor: t.dark ? "#2B2B2D" : "#FFFFFF"
        glass: root.settingsGlass
        shaderUrl: root.glassShaderUrl
        glassLiquid: root.glassLiquid
        glassRim: root.glassRim
        glassGrain: root.glassGrain
        glassTint: root.glassOpacity
        borderTint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
        onGlassFailed: root.glassState = "failed"
    }

    // macOS push button
    component SButton: Rectangle {
        id: b
        required property var t
        property string text: ""
        property bool filledDestructive: false
        signal clicked()
        width: lbl.implicitWidth + 26
        height: 24
        radius: 10
        opacity: enabled ? 1 : 0.45
        color: filledDestructive
               ? (ma.pressed ? "#D70015" : (ma.containsMouse ? "#FF453A" : "#FF3B30"))
               : (ma.pressed ? t.buttonPressed : t.button)
        border.width: filledDestructive ? 0 : 1
        border.color: t.buttonBorder
        Text {
            id: lbl
            anchors.centerIn: parent
            text: b.text
            color: b.filledDestructive ? "white" : (b.destructive ? b.t.danger : b.t.text)
            font.family: root.fontForWeight(Font.Normal, b.t.fam)
            font.pixelSize: 13
        }
        MouseArea { id: ma; anchors.fill: parent; hoverEnabled: true; onClicked: b.clicked() }
    }

    // Light / Dark appearance thumbnail
    component SThemeTile: Item {
        id: tile
        required property var t
        property bool dark: false
        property bool split: false            // Auto: left half light, right half dark
        property bool selected: false
        property string label: ""
        signal clicked()
        width: 84; height: 78
        readonly property bool leftDark: split ? false : dark
        // the little desktop picture (left half, or the whole tile)
        Item {
            width: 84; height: 56
            Rectangle { width: 84; height: 56; radius: 8; color: tile.leftDark ? "#141416" : "#D9DDE6" }
            Rectangle {   // mini window
                x: 14; y: 9
                width: 56; height: 32
                radius: 4
                color: tile.leftDark ? "#2C2C2E" : "#FFFFFF"
                Rectangle { x: 0; y: 0; width: 15; height: parent.height; radius: 4; color: tile.leftDark ? "#3A3A3C" : "#E9E9EE" }
                Rectangle { x: 20; y: 7;  width: 28; height: 3; radius: 1.5; color: tile.leftDark ? "#5A5A5E" : "#C8C8CE" }
                Rectangle { x: 20; y: 14; width: 20; height: 3; radius: 1.5; color: tile.leftDark ? "#48484A" : "#DADADF" }
                Rectangle { x: 20; y: 21; width: 24; height: 3; radius: 1.5; color: tile.leftDark ? "#48484A" : "#DADADF" }
            }
            Rectangle {   // mini dock
                x: 26; y: 46
                width: 32; height: 6
                radius: 3
                color: tile.leftDark ? Qt.rgba(1, 1, 1, 0.28) : Qt.rgba(1, 1, 1, 0.75)
            }
        }
        // Auto: the right half is the dark picture
        Item {
            visible: tile.split
            x: 42; width: 42; height: 56
            clip: true
            Item {
                x: -42; width: 84; height: 56
                Rectangle { width: 84; height: 56; radius: 8; color: true ? "#141416" : "#D9DDE6" }
                Rectangle {   // mini window
                    x: 14; y: 9
                    width: 56; height: 32
                    radius: 4
                    color: true ? "#2C2C2E" : "#FFFFFF"
                    Rectangle { x: 0; y: 0; width: 15; height: parent.height; radius: 4; color: true ? "#3A3A3C" : "#E9E9EE" }
                    Rectangle { x: 20; y: 7;  width: 28; height: 3; radius: 1.5; color: true ? "#5A5A5E" : "#C8C8CE" }
                    Rectangle { x: 20; y: 14; width: 20; height: 3; radius: 1.5; color: true ? "#48484A" : "#DADADF" }
                    Rectangle { x: 20; y: 21; width: 24; height: 3; radius: 1.5; color: true ? "#48484A" : "#DADADF" }
                }
                Rectangle {   // mini dock
                    x: 26; y: 46
                    width: 32; height: 6
                    radius: 3
                    color: true ? Qt.rgba(1, 1, 1, 0.28) : Qt.rgba(1, 1, 1, 0.75)
                }
            }
        }
        Rectangle {   // selection / outline ring
            width: 84; height: 56
            radius: 8
            color: "transparent"
            border.width: tile.selected ? 3 : 1
            border.color: tile.selected ? tile.t.accent : tile.t.sep
        }
        Text {
            y: 60
            anchors.horizontalCenter: parent.horizontalCenter
            text: I18n.tr(tile.label)
            color: tile.t.text
            font.family: root.fontForWeight(Font.Normal, tile.t.fam)
            font.pixelSize: 12
        }
        MouseArea { anchors.fill: parent; onClicked: tile.clicked() }
    }

    component GlassPlayControl: Item {
        id: playControl
        required property var t
        property string symbol: "more"
        property color glyphTint: "#E8E8EC"
        property bool searchField: false
        property bool grouped: false
        property var backdrop: null
        property size backdropSize: Qt.size(1, 1)
        property point backdropOrigin: Qt.point(0, 0)
        property alias query: queryInput.text
        signal activated()
        signal submitted(string value)
        width: searchField ? 175 : 45
        height: 45
        property real pressT: 0
        Behavior on pressT { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }
        transform: Scale {
            origin.x: playControl.width / 2; origin.y: playControl.height / 2
            xScale: 1 - 0.02 * playControl.pressT
            yScale: 1 - 0.02 * playControl.pressT
        }
        GlassSlab {
            visible: !playControl.grouped
            anchors.fill: parent
            src: playControl.backdrop
            srcSize: playControl.backdropSize
            origin: playControl.backdropOrigin
            cornerR: height / 2
            glass: root.settingsGlass
            shaderUrl: root.glassShaderUrl
            dark: true
            baseColor: "#151313"
            thickness: 15
            strengthMul: 0.82
            liquid: root.glassLiquid
            rim: root.glassRim * 0.25
            grain: root.glassGrain
            tint: 0.18
            blurPx: root.glassBlur / 6
            shadowAmt: 0.18
            onFailed: root.glassState = "failed"
        }
        Rectangle {
            visible: !playControl.grouped
            anchors.fill: parent
            radius: parent.height / 2
            color: Qt.rgba(0.06, 0.05, 0.05, root.previewControlShade)
            border.width: 0
        }
        Canvas {
            visible: !playControl.searchField
            anchors.centerIn: parent
            width: 24; height: 24
            opacity: 0.7
            onPaint: {
                var ctx = getContext("2d"); ctx.reset();
                ctx.strokeStyle = playControl.glyphTint;
                ctx.fillStyle = ctx.strokeStyle;
                ctx.lineWidth = 1.6; ctx.lineCap = "round"; ctx.lineJoin = "round";
                if (playControl.symbol === "copy") {
                    ctx.translate(12, 11.4); ctx.scale(1.2, 1.2); ctx.translate(-9, -9);
                } else {
                    ctx.translate(12, 12); ctx.scale(1.2, 1.2); ctx.translate(-9, -9);
                }
                if (playControl.symbol === "share") {
                    ctx.beginPath(); ctx.moveTo(9, 12); ctx.lineTo(9, 3); ctx.stroke();
                    ctx.beginPath(); ctx.moveTo(5.5, 6.5); ctx.lineTo(9, 3); ctx.lineTo(12.5, 6.5); ctx.stroke();
                    ctx.beginPath(); ctx.moveTo(4, 8.5); ctx.lineTo(4, 13.5);
                    ctx.quadraticCurveTo(4, 15, 5.5, 15); ctx.lineTo(12.5, 15);
                    ctx.quadraticCurveTo(14, 15, 14, 13.5); ctx.lineTo(14, 8.5); ctx.stroke();
                } else if (playControl.symbol === "more") {
                    for (var i = 0; i < 3; i++) { ctx.beginPath(); ctx.arc(4 + i * 5, 9, 1.15, 0, Math.PI * 2); ctx.fill(); }
                } else if (playControl.symbol === "copy") {
                    function roundedRect(x, y, w, h, r) {
                        ctx.beginPath(); ctx.moveTo(x + r, y); ctx.lineTo(x + w - r, y);
                        ctx.quadraticCurveTo(x + w, y, x + w, y + r); ctx.lineTo(x + w, y + h - r);
                        ctx.quadraticCurveTo(x + w, y + h, x + w - r, y + h); ctx.lineTo(x + r, y + h);
                        ctx.quadraticCurveTo(x, y + h, x, y + h - r); ctx.lineTo(x, y + r);
                        ctx.quadraticCurveTo(x, y, x + r, y); ctx.stroke();
                    }
                    roundedRect(6, 3, 9, 11, 2);
                    roundedRect(3, 6, 9, 10, 2);
                }
            }
        }
        Item {
            visible: playControl.searchField
            x: 11; anchors.verticalCenter: parent.verticalCenter
            width: 15; height: 15
            Canvas {
                anchors.fill: parent
                onPaint: {
                    var ctx = getContext("2d"); ctx.reset(); ctx.strokeStyle = Qt.rgba(1, 1, 1, 0.9);
                    ctx.lineWidth = 1.6; ctx.lineCap = "round";
                    ctx.beginPath(); ctx.arc(6, 6, 4.2, 0, Math.PI * 2); ctx.stroke();
                    ctx.beginPath(); ctx.moveTo(9.2, 9.2); ctx.lineTo(13.5, 13.5); ctx.stroke();
                }
            }
        }
        TextInput {
            id: queryInput
            visible: playControl.searchField
            z: 3
            x: 31; width: parent.width - 40
            anchors.verticalCenter: parent.verticalCenter
            clip: true; selectByMouse: true
            color: "white"
            selectionColor: playControl.t.textHighlight
            font.family: root.fontForWeight(Font.Normal, playControl.t.fam); font.pixelSize: 13
            onAccepted: playControl.submitted(text)
        }
        Text {
            visible: playControl.searchField && queryInput.text === ""
            z: 4
            x: 31; anchors.verticalCenter: parent.verticalCenter
            text: I18n.tr("Search")
            color: Qt.rgba(1, 1, 1, 0.72)
            font.family: root.fontForWeight(Font.Normal, playControl.t.fam); font.pixelSize: 13
        }
        MouseArea {
            z: playControl.searchField ? 2 : 3
            anchors.fill: parent
            acceptedButtons: Qt.LeftButton
            onPressed: playControl.pressT = 1
            onReleased: playControl.pressT = 0
            onCanceled: playControl.pressT = 0
            onClicked: {
                if (playControl.searchField) queryInput.forceActiveFocus();
                else playControl.activated();
            }
        }
    }

    component GlassScaleIcon: Item {
        property bool filled: false
        property color tint: "white"
        property color background: "transparent"
        width: 19; height: 22
        Image {
            id: scaleIconSource
            width: 20; height: 16
            anchors.centerIn: parent
            source: parent.filled ? Qt.resolvedUrl("../assets/glass-scale-filled.svg") : Qt.resolvedUrl("../assets/glass-scale-outline.svg")
            sourceSize: Qt.size(190, 152)
            smooth: true; mipmap: true
            visible: false
        }
        MultiEffect {
            anchors.fill: scaleIconSource
            source: scaleIconSource
            colorization: 1
            colorizationColor: parent.tint
        }
    }

    // Colored rounded-square sidebar icon with a tiny drawn glyph
    component SGlyph: Rectangle {
        id: gl
        property string kind: ""
        property string fam: "Open Runde"   // the selected UI font (set by the sidebar)
        property string wg: ""          // a menu-bar glyph (WGlyph.qml) instead of the hand-drawn kinds below
        property color c1: "#4FA8FF"
        property color c2: "#0A6CFF"
        width: 24; height: 24; radius: 6
        gradient: Gradient {
            GradientStop { position: 0.0; color: gl.c1 }
            GradientStop { position: 1.0; color: gl.c2 }
        }
        border.width: 1
        border.color: Qt.rgba(0, 0, 0, 0.14)

        WGlyph { visible: gl.wg !== "" && gl.wg !== "wifi"; anchors.centerIn: parent; width: 16; height: 16; kind: gl.wg; color: "white" }
        WifiGlyph { visible: gl.wg === "wifi"; anchors.centerIn: parent; width: 16; height: 12; color: "white" }
        Item {
            anchors.centerIn: parent
            width: 16; height: 16
            visible: gl.wg === ""

            // dock
            Item {
                visible: gl.kind === "dock"; anchors.fill: parent
                Rectangle { x: 1; y: 11; width: 14; height: 4; radius: 2; color: "white" }
                Rectangle { x: 2;    y: 4.5; width: 3.4; height: 3.4; radius: 1; color: "white" }
                Rectangle { x: 6.3;  y: 4.5; width: 3.4; height: 3.4; radius: 1; color: "white" }
                Rectangle { x: 10.6; y: 4.5; width: 3.4; height: 3.4; radius: 1; color: "white" }
            }
            // appearance (half-filled circle)
            Item {
                visible: gl.kind === "appearance"; anchors.fill: parent
                Rectangle {
                    x: 1.5; y: 1.5; width: 13; height: 13; radius: 6.5
                    color: "transparent"; border.width: 2; border.color: "white"
                }
                Item {
                    x: 8; y: 1.5; width: 6.5; height: 13; clip: true
                    Rectangle { x: -6.5; width: 13; height: 13; radius: 6.5; color: "white" }
                }
            }
            // siri (apple intelligence)
            Image {
                visible: gl.kind === "siri"
                anchors.centerIn: parent
                width: 15; height: 15
                source: "../assets/apple-intelligence.svg"
                sourceSize: Qt.size(30, 30)
                smooth: true
                mipmap: true
            }
            // behavior (two toggles)
            Item {
                visible: gl.kind === "behavior"; anchors.fill: parent
                Rectangle { x: 1; y: 2; width: 14; height: 5.5; radius: 2.75; color: "white" }
                Rectangle { x: 10.2; y: 3.2; width: 3.1; height: 3.1; radius: 1.55; color: gl.c2 }
                Rectangle {
                    x: 1; y: 9.5; width: 14; height: 5.5; radius: 2.75
                    color: "transparent"; border.width: 1; border.color: "white"
                }
                Rectangle { x: 2.7; y: 10.7; width: 3.1; height: 3.1; radius: 1.55; color: "white" }
            }
            // widgets (three tiles and an empty slot)
            Item {
                visible: gl.kind === "widgets"; anchors.fill: parent
                Rectangle { x: 1.5; y: 1.5; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 8.9; y: 1.5; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 1.5; y: 8.9; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 8.9; y: 8.9; width: 5.6; height: 5.6; radius: 1.6; color: "transparent"; border.width: 1.2; border.color: "white" }
            }
            // applications (2×2 grid)
            Item {
                visible: gl.kind === "apps"; anchors.fill: parent
                Rectangle { x: 1.5; y: 1.5; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 8.9; y: 1.5; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 1.5; y: 8.9; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
                Rectangle { x: 8.9; y: 8.9; width: 5.6; height: 5.6; radius: 1.6; color: "white" }
            }
            // menu bar
            Item {
                visible: gl.kind === "menubar"; anchors.fill: parent
                Rectangle { x: 1; y: 2; width: 14; height: 4.5; radius: 1.5; color: "white" }
                Rectangle { x: 2.5; y: 3.4; width: 4; height: 1.6; radius: 0.8; color: gl.c2 }
                Rectangle {
                    x: 1; y: 8.5; width: 14; height: 6.5; radius: 2
                    color: "transparent"; border.width: 1; border.color: "white"
                }
            }
            // wallpaper (picture with a sun and hills)
            Item {
                visible: gl.kind === "wallpaper"; anchors.fill: parent
                Rectangle {
                    x: 1; y: 2.5; width: 14; height: 11; radius: 2
                    color: "transparent"; border.width: 1.5; border.color: "white"
                }
                Rectangle { x: 9.5; y: 4.6; width: 2.8; height: 2.8; radius: 1.4; color: "white" }
                Canvas {
                    anchors.fill: parent
                    onPaint: {
                        var c = getContext("2d"); c.reset(); c.fillStyle = "white";
                        c.beginPath(); c.moveTo(2.5, 12.5); c.lineTo(6.2, 7.6); c.lineTo(9.2, 11); c.lineTo(10.8, 9.4); c.lineTo(13.5, 12.5); c.closePath(); c.fill();
                    }
                }
            }
            // screen time (rounded hourglass)
            Item {
                visible: gl.kind === "screentime"; anchors.fill: parent
                Canvas {
                    anchors.fill: parent
                    onPaint: {
                        var c = getContext("2d");
                        c.reset();
                        c.strokeStyle = "white";
                        c.lineWidth = 1.7;
                        c.lineJoin = "round";
                        c.lineCap = "round";
                        c.beginPath();
                        c.moveTo(3.2, 3.2); c.lineTo(12.8, 3.2); c.lineTo(10.2, 7.6); c.lineTo(10.2, 8.5); c.lineTo(12.8, 12.8); c.lineTo(3.2, 12.8); c.lineTo(5.8, 8.5); c.lineTo(5.8, 7.6); c.closePath();
                        c.stroke();
                        c.beginPath();
                        c.moveTo(5.8, 7.6); c.lineTo(10.2, 7.6);
                        c.moveTo(5.8, 8.5); c.lineTo(10.2, 8.5);
                        c.stroke();
                    }
                }
                Rectangle {
                    x: 4; y: 2; width: 8; height: 12; radius: 2
                    color: "transparent"; border.width: 1.2; border.color: "white"
                }
            }
            // about
            Item {
                visible: gl.kind === "about"; anchors.fill: parent
                Rectangle {
                    x: 1; y: 1; width: 14; height: 14; radius: 7
                    color: "transparent"; border.width: 2; border.color: "white"
                }
                Text {
                    anchors.centerIn: parent
                    text: "i"
                    color: "white"
                    font.family: Fonts.forWeight(Font.Bold, gl.fam); font.pixelSize: 10
                    font.bold: true
                }
            }
        }
    }

    // ─────────────────────────── THE WINDOW ───────────────────────────
    Window {
        id: prefsWindow
        title: "System Settings"
        // NOT bindings: a bound size gets re-applied by Qt and snaps the window back while it is being resized by hand.
        // The size is set once when the window opens and again only when the UI scale itself changes (see below).
        width: 895
        height: 730
        minimumWidth: 400
        minimumHeight: 300
        visible: false
        color: "transparent"
        flags: Qt.Window | Qt.FramelessWindowHint

        // where this window sits on its monitor, for the glass sidebar's backdrop
        QtObject {
            id: prefsGlassGeo
            readonly property var g: {
                var cs = root.glassClients || [], ms = root.hub ? (root.hub.monData || []) : [];
                for (var i = 0; i < cs.length; i++) {
                    var c = cs[i];
                    if (c.title !== prefsWindow.title || !c.mapped) continue;
                    for (var j = 0; j < ms.length; j++) {
                        var mm = ms[j];
                        if (mm.id !== c.monitor) continue;
                        var sc = mm.scale || 1;
                        return { x: c.at[0] - mm.x, y: c.at[1] - mm.y, mw: mm.width / sc, mh: mm.height / sc, mon: mm.name };
                    }
                }
                return null;
            }
            readonly property bool ok: g !== null
            // the window content is drawn scaled by the UI scale, so these are expressed in that scaled coordinate space
            readonly property real x: ok ? g.x / root.uiS : 0
            readonly property real y: ok ? g.y / root.uiS : 0
            readonly property real mw: ok ? g.mw / root.uiS : 1
            readonly property real mh: ok ? g.mh / root.uiS : 1
            readonly property string mon: ok ? g.mon : ""
        }

        // ── navigation state ──
        property int cur: 0
        property var backStack: []
        property var fwdStack: []
        property string query: ""
        property string glassPreviewQuery: ""

        // grouped like macOS System Settings (sec = sidebar section; a gap is drawn between sections)
        readonly property var panes: [
            // 1 · Connectivity
            { id: "wifi",       sec: 1, name: "Wi-Fi",           wg: "wifi",       c1: "#3D9BFF", c2: "#0A6CFF", keys: "wireless network internet ssid join" },
            { id: "bluetooth",  sec: 1, name: "Bluetooth",       wg: "bluetooth",  c1: "#3D9BFF", c2: "#0A6CFF", keys: "devices pair headphones mouse keyboard" },
            { id: "network",    sec: 1, name: "Network",         wg: "ethernet",   c1: "#3D9BFF", c2: "#0A6CFF", keys: "ethernet ip address vpn tailscale connection" },
            // 2 · System
            { id: "general",    sec: 2, name: "General",         glyph: "behavior", c1: "#8E8E93", c2: "#636366", keys: "language shell enable disable dock menu bar panel show hide off on" },
            { id: "appearance", sec: 2, name: "Appearance",      glyph: "appearance", c1: "#3A3A3C", c2: "#1C1C1E", keys: "theme dark light auto mode accent color glass liquid apple style blur font spotlight top bar menus" },
            { id: "siri",       sec: 2, name: "Apple Intelligence & Siri", glyph: "siri", c1: "#00F0FF", c2: "#FF2D55", keys: "siri voice assistant ai gemini intelligence wake word edge glow type to siri" },
            { id: "wallpaper",  sec: 2, name: "Wallpaper",       glyph: "wallpaper", c1: "#5AC8FA", c2: "#007AFF", keys: "wallpaper background picture image video animated live motion desktop dynamic" },
            { id: "displays",   sec: 2, name: "Displays",        wg: "sun",        c1: "#3D9BFF", c2: "#0A6CFF", keys: "brightness night shift monitor resolution refresh scale" },
            { id: "battery",    sec: 2, name: "Battery",         wg: "bolt",       c1: "#4CD964", c2: "#28A745", keys: "power energy charge profile performance game mode gaming fullscreen" },
            // 3 · Desktop
            { id: "dock",       sec: 3, name: "Desktop & Dock",  glyph: "dock",     c1: "#2C2C2E", c2: "#1C1C1E", keys: "size icon magnification zoom spacing margin distance corner radius round square edge hide auto labels indicators bounce trash monitor preview app switcher alt tab window title bar titlebar buttons traffic lights minimize minimise close" },
            { id: "menubar",    sec: 3, name: "Menu Bar",        glyph: "menubar",  c1: "#3D9BFF", c2: "#0A6CFF", keys: "panel bar height clock date seconds 24 hour battery tray search spotlight week monday style liquid bluetooth screenshots appearance light dark auto" },
            { id: "controlcenter", sec: 3, name: "Control Center", wg: "cc",       c1: "#8E8E93", c2: "#636366", keys: "modules tiles controls" },
            { id: "widgets",    sec: 3, name: "Widgets",         glyph: "widgets",  c1: "#FF9F0A", c2: "#FF7A00", keys: "desktop widgets weather clock calendar player image photo battery stocks crypto markets reminders tasks todo add remove arrange edit size temperature fahrenheit celsius city location" },
            // 4 · Notifications & Sound
            { id: "notifications", sec: 4, name: "Notifications", wg: "bell",      c1: "#FF5E57", c2: "#E8342A", keys: "alerts banners popups do not disturb screenshot" },
            { id: "sound",      sec: 4, name: "Sound",           wg: "speaker",    c1: "#FF5E7E", c2: "#E8344F", keys: "volume output input microphone speakers headphones effects ui sounds" },
            { id: "focus",      sec: 4, name: "Focus",           wg: "moon",       c1: "#7D7AFF", c2: "#5856D6", keys: "do not disturb keep awake sleep" },
            { id: "screentime", sec: 4, name: "Screen Time",     glyph: "screentime", c1: "#8C7BFF", c2: "#5A6CFF", keys: "screen time app usage digital wellbeing focus allowance schedules downtime" },
            // 5 · Security & Accounts
            { id: "lockscreen", sec: 5, name: "Lock Screen",     wg: "lock",       c1: "#3A3A3C", c2: "#1C1C1E", keys: "lock password album lyrics media clock" },
            { id: "users",      sec: 5, name: "Users & Groups",  wg: "smile",      c1: "#3D9BFF", c2: "#0A6CFF", keys: "account user name picture avatar" },
            // 6 · Input
            { id: "keyboard",   sec: 6, name: "Keyboard",        wg: "keyboard",   c1: "#A7A7AD", c2: "#7C7C82", keys: "repeat rate delay layout typing" },
            { id: "mouse",      sec: 6, name: "Mouse",           wg: "mouse",      c1: "#A7A7AD", c2: "#7C7C82", keys: "tracking speed scroll natural" },
            { id: "trackpad",   sec: 6, name: "Trackpad",        wg: "trackpad",   c1: "#A7A7AD", c2: "#7C7C82", keys: "tap click natural scroll touchpad gestures" },
            // 7 · Apps & About
            { id: "apps",       sec: 7, name: "Applications",    glyph: "apps",     c1: "#FFB340", c2: "#FF9500", keys: "pinned apps keep remove reset dock" },
            { id: "about",      sec: 7, name: "About",           glyph: "about",    c1: "#A7A7AD", c2: "#7C7C82", keys: "version reset config folder macdock macbar shell27" }
        ]

        readonly property var filtered: {
            var q = query.trim().toLowerCase();
            var out = [];
            for (var i = 0; i < panes.length; i++) {
                var hay = (panes[i].name + " " + panes[i].keys).toLowerCase();
                if (q === "" || hay.indexOf(q) >= 0) out.push(i);
            }
            return out;
        }

        function go(i) {
            if (i === cur) return;
            backStack = backStack.concat([cur]);
            fwdStack = [];
            cur = i;
        }
        function back() {
            if (backStack.length === 0) return;
            var b = backStack.slice();
            var p = b.pop();
            fwdStack = fwdStack.concat([cur]);
            backStack = b;
            cur = p;
        }
        function forward() {
            if (fwdStack.length === 0) return;
            var f = fwdStack.slice();
            var p = f.pop();
            backStack = backStack.concat([cur]);
            fwdStack = f;
            cur = p;
        }
        onCurChanged: {
            flick.contentY = 0;
            if (root.settingsReady) root.lastPrefsPane = panes[cur].id;
        }

        Shortcut { sequences: ["Escape", "Ctrl+W"]; onActivated: prefsWindow.visible = false }

        Timer { id: settingsCaptureRelease; interval: 800 }

        // Settings always opens as a floating, centred window: the shell registers its own window rule (root.registerSettingsRule),
        // so no windowrule is needed in the Hyprland config. The dispatches below are only the fallback / re-apply.
        onVisibleChanged: {
            if (visible) {
            settingsCaptureRelease.stop();
                searchInput.focus = false;
                root.registerSettingsRule(false);
                if (root.bar) { root.bar.updateDialogOpen = root.bar.updateState === "available"; root.bar.checkForUpdates(true); }
                showNormal(); applyScaledSize(); floatTries = 0; floatTimer.restart();
                if (root.glassState === "idle") root.startGlass();
            } else {
                searchInput.focus = false;
                settingsCaptureRelease.restart();
            }
        }
        onActiveChanged: if (!active) searchInput.focus = false
        property int floatTries: 0
        readonly property int preferredWidth: Math.round(895 * root.uiS)
        readonly property int preferredHeight: Math.round(730 * root.uiS)
        // the UI scale changed while the window is open: Hyprland keeps the old floating size (and its blur / shadow region), so
        // tell it the new size again
        function applyScaledSize() {
            minimumWidth = Math.round(560 * root.uiS); minimumHeight = Math.round(380 * root.uiS);
            width = preferredWidth; height = preferredHeight;
        }
        function beginNativeResize(edges) {
            floatTimer.stop();
            prefsWindow.startSystemResize(edges);
        }
        Component.onCompleted: applyScaledSize()
        Connections {
            target: root
            function onUiSChanged() { prefsWindow.applyScaledSize(); if (prefsWindow.visible) { prefsWindow.floatTries = 0; floatTimer.restart(); } }
        }
        Timer {
            id: floatTimer
            interval: 60
            repeat: true
            onTriggered: {
                // the compositor maps the window a moment after it becomes visible: send the dispatches a few times
                var sel = 'window = "title:^(' + prefsWindow.title + ')$"';
                Hyprland.dispatch('hl.dsp.window.float({ action = "enable", ' + sel + ' })');
                Hyprland.dispatch('hl.dsp.window.fullscreen({ mode = "maximized", action = "unset", ' + sel + ' })');
                // the window draws its own macOS-style edge: no Hyprland border, and Hyprland's rounding (used for its
                // shadow and the blur behind the sidebar) matches the window's own corner radius
                Hyprland.dispatch('hl.dsp.window.set_prop({ prop = "border_size", value = "0", ' + sel + ' })');
                Hyprland.dispatch('hl.dsp.window.set_prop({ prop = "rounding", value = "' + Math.round(frame.radius * root.uiS) + '", ' + sel + ' })');
                // Hyprland can remember an older floating size; reapply the compact size after mapping.
                if (prefsWindow.floatTries >= 2) {
                    Hyprland.dispatch('hl.dsp.window.resize({ x = ' + prefsWindow.preferredWidth + ', y = ' + prefsWindow.preferredHeight + ', "exact", ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.center({ ' + sel + ' })');
                }
                if (++prefsWindow.floatTries >= 12) stop();
            }
        }

        // ── palette ──
        QtObject {
            id: pal
            readonly property bool dark: root.darkMode
            readonly property string fam: root.fontFamily
            readonly property color accent: root.accent
            readonly property color textHighlight: root.textHighlightColor
            readonly property bool glass: root.liquidActive
            readonly property color content: glass ? (dark ? Qt.rgba(0.09, 0.09, 0.10, 0.58) : Qt.rgba(0.97, 0.97, 0.98, 0.62))
                                                   : (dark ? "#1E1E1E" : "#F5F5F7")
            readonly property color sidebar: dark ? "#292929" : "#E9E9EC"
            // the pages are opaque (only the sidebar is translucent), so the cards are solid too
            readonly property color contentSolid: dark ? "#1E1E1E" : "#F5F5F7"
            readonly property color sidebarGlass: dark ? Qt.rgba(0.17, 0.17, 0.18, 0.55) : Qt.rgba(0.94, 0.94, 0.96, 0.60)
            readonly property color card: dark ? "#2B2B2D" : "#FFFFFF"
            readonly property color cardBorder: dark ? Qt.rgba(1, 1, 1, 0.06) : Qt.rgba(0, 0, 0, 0.12)
            readonly property color windowBorder: dark ? Qt.rgba(1, 1, 1, 0.16) : Qt.rgba(0, 0, 0, 0.22)
            // two-tone macOS window edge: a thin dark line outside, a soft highlight just inside it
            readonly property color edgeOuter: Qt.rgba(1, 1, 1, 0.50)
            readonly property color edgeInner: dark ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(1, 1, 1, 0.65)
            readonly property color sep: dark ? Qt.rgba(1, 1, 1, 0.09) : Qt.rgba(0, 0, 0, 0.12)
            readonly property color text: dark ? "#F5F5F7" : "#1D1D1F"
            readonly property color text2: dark ? Qt.rgba(1, 1, 1, 0.56) : Qt.rgba(0, 0, 0, 0.52)
            readonly property color text3: dark ? Qt.rgba(1, 1, 1, 0.32) : Qt.rgba(0, 0, 0, 0.30)
            readonly property color track: dark ? Qt.rgba(1, 1, 1, 0.20) : Qt.rgba(0, 0, 0, 0.13)
            readonly property color switchOff: dark ? Qt.rgba(1, 1, 1, 0.22) : Qt.rgba(0, 0, 0, 0.14)
            readonly property color ctrl: dark ? Qt.rgba(1, 1, 1, 0.10) : Qt.rgba(0, 0, 0, 0.06)
            readonly property color ctrlSel: dark ? "#636366" : "#FFFFFF"
            readonly property color button: dark ? Qt.rgba(1, 1, 1, 0.13) : "#FFFFFF"
            readonly property color buttonPressed: dark ? Qt.rgba(1, 1, 1, 0.24) : "#E4E4E7"
            readonly property color buttonBorder: dark ? Qt.rgba(1, 1, 1, 0.08) : Qt.rgba(0, 0, 0, 0.20)
            readonly property color field: dark ? Qt.rgba(1, 1, 1, 0.09) : Qt.rgba(0, 0, 0, 0.06)
            readonly property color hover: dark ? Qt.rgba(1, 1, 1, 0.06) : Qt.rgba(0, 0, 0, 0.05)
            readonly property color selInactive: dark ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.12)
            function lightBorder(active, c) { return active ? Qt.darker(c, dark ? 1.12 : 1.22) : "transparent"; }
            readonly property color lightOff: dark ? Qt.rgba(1, 1, 1, 0.20) : Qt.rgba(0, 0, 0, 0.15)
            readonly property color danger: "#FF453A"
        }

        NumberAnimation { id: fadeIn; target: paneLoader; property: "opacity"; from: 0; to: 1; duration: 160 }

        // ── frame ──
        Rectangle {
            id: frame
            // drawn at a scaled size: the whole window content shrinks with the UI scale, the window itself shrinks to match
            width: parent.width / root.uiS; height: parent.height / root.uiS
            scale: root.uiS; transformOrigin: Item.TopLeft
            radius: 18
            color: "transparent"        // the sidebar is translucent (blur of what is behind the window), the pages are opaque
            border.width: 2
            border.color: pal.edgeOuter

            // inner highlight (on top of everything, never takes the mouse)
            Rectangle {
                anchors.fill: parent; anchors.margins: 1
                radius: frame.radius - 1
                color: "transparent"
                border.width: 1; border.color: pal.edgeInner
                z: 900
            }

            // "New update x.x.x": shown by itself when Settings opens and a newer version exists. Nothing is downloaded.
            Item {
                id: updateOverlay
                anchors.fill: parent
                z: 1000
                visible: root.bar && root.bar.updateDialogOpen
                MouseArea { anchors.fill: parent; hoverEnabled: true; acceptedButtons: Qt.AllButtons }     // modal: blocks the page underneath
                Rectangle { anchors.fill: parent; radius: frame.radius; color: Qt.rgba(0, 0, 0, pal.dark ? 0.45 : 0.25) }
                Rectangle {
                    anchors.centerIn: parent
                    width: 300; height: 176
                    radius: 14
                    color: pal.contentSolid
                    border.width: 1; border.color: pal.buttonBorder
                    Text {
                        x: 0; y: 28; width: parent.width
                        horizontalAlignment: Text.AlignHCenter
                        text: I18n.tr("New update ") + (root.bar ? root.bar.updateVersion : "")
                        color: pal.text
                        font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.weight: Font.DemiBold
                        font.pixelSize: 17
                    }
                    Text {
                        x: 20; y: 62; width: parent.width - 40
                        horizontalAlignment: Text.AlignHCenter
                        wrapMode: Text.WordWrap
                        text: I18n.tr("A newer version of shell27 is available.")
                        color: pal.text2
                        font.family: root.fontForWeight(Font.Normal, pal.fam)
                        font.pixelSize: 13
                    }
                    Row {
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.bottom: parent.bottom; anchors.bottomMargin: 20
                        spacing: 10
                        SButton {
                            t: pal
                            text: I18n.tr("Update")
                            onClicked: { if (root.bar) root.bar.openUpdateLink(); }
                        }
                        SButton {
                            t: pal
                            text: I18n.tr("Close")
                            onClicked: { if (root.bar) root.bar.updateDialogOpen = false; }
                        }
                    }
                }
            }

            // opaque page area: from the sidebar's right edge to the window edge (rounded on the right only)
            TapHandler {
                acceptedButtons: Qt.LeftButton
                onTapped: {
                    var pointInSearch = search.mapFromItem(frame, point.position);
                    if (!search.contains(pointInSearch)) searchInput.focus = false;
                }
            }
            Rectangle {
                x: sidebar.x + sidebar.width; y: 1
                width: parent.width - x - 1; height: parent.height - 2
                radius: 11
                color: pal.contentSolid
                Rectangle { anchors.left: parent.left; width: 12; height: parent.height; color: parent.color }
            }

            // Native interactive Wayland resizing updates the window and its anchored contents continuously.
            MouseArea { x: 12; y: 0; width: parent.width - 24; height: 6; z: 1000; cursorShape: Qt.SizeVerCursor; onPressed: prefsWindow.beginNativeResize(Qt.TopEdge) }
            MouseArea { x: 12; y: parent.height - 6; width: parent.width - 24; height: 6; z: 1000; cursorShape: Qt.SizeVerCursor; onPressed: prefsWindow.beginNativeResize(Qt.BottomEdge) }
            MouseArea { x: 0; y: 12; width: 6; height: parent.height - 24; z: 1000; cursorShape: Qt.SizeHorCursor; onPressed: prefsWindow.beginNativeResize(Qt.LeftEdge) }
            MouseArea { x: parent.width - 6; y: 12; width: 6; height: parent.height - 24; z: 1000; cursorShape: Qt.SizeHorCursor; onPressed: prefsWindow.beginNativeResize(Qt.RightEdge) }
            MouseArea { x: 0; y: 0; width: 12; height: 12; z: 1001; cursorShape: Qt.SizeFDiagCursor; onPressed: prefsWindow.beginNativeResize(Qt.TopEdge | Qt.LeftEdge) }
            MouseArea { x: parent.width - 12; y: 0; width: 12; height: 12; z: 1001; cursorShape: Qt.SizeBDiagCursor; onPressed: prefsWindow.beginNativeResize(Qt.TopEdge | Qt.RightEdge) }
            MouseArea { x: 0; y: parent.height - 12; width: 12; height: 12; z: 1001; cursorShape: Qt.SizeBDiagCursor; onPressed: prefsWindow.beginNativeResize(Qt.BottomEdge | Qt.LeftEdge) }
            MouseArea { x: parent.width - 12; y: parent.height - 12; width: 12; height: 12; z: 1001; cursorShape: Qt.SizeFDiagCursor; onPressed: prefsWindow.beginNativeResize(Qt.BottomEdge | Qt.RightEdge) }

            // drag the window by its top strip
            Item {
                z: 3        // above the page scroller (which now reaches the top), below the sidebar with the traffic lights
                width: parent.width
                height: 52
                DragHandler {
                    target: null
                    onActiveChanged: if (active) prefsWindow.startSystemMove()
                }
            }

            // ───────── sidebar ─────────
            Rectangle {
                id: sidebar
                z: 4
                // the sidebar is the normal flat one, attached to the window edge (set floating to true for the inset glass card)
                readonly property bool floating: false
                x: sidebar.floating ? 8 : 1; y: sidebar.floating ? 8 : 1
                width: sidebar.floating ? 224 : 232
                height: parent.height - (sidebar.floating ? 16 : 2)
                radius: sidebar.floating ? 18 : 11
                // frosted: a translucent pane over Hyprland's blur of what's behind the window (no Liquid Glass shader)
                color: sidebar.floating ? (pal.dark ? Qt.rgba(1, 1, 1, 0.06) : Qt.rgba(1, 1, 1, 0.35)) : "transparent"
                border.width: sidebar.floating ? 1 : 0
                border.color: pal.dark ? Qt.rgba(1, 1, 1, 0.10) : Qt.rgba(0, 0, 0, 0.08)
                // translucent fill, drawn as ONE layer so the rounded body and the square right edge don't add up to a darker band:
                // both shapes are opaque inside the layer, and the layer carries the translucency
                Item {
                    visible: !sidebar.floating
                    anchors.fill: parent
                    z: -1
                    layer.enabled: true
                    opacity: pal.sidebarGlass.a
                    Rectangle { anchors.fill: parent; radius: sidebar.radius; color: Qt.rgba(pal.sidebarGlass.r, pal.sidebarGlass.g, pal.sidebarGlass.b, 1) }
                    Rectangle { anchors.right: parent.right; width: 14; height: parent.height; color: Qt.rgba(pal.sidebarGlass.r, pal.sidebarGlass.g, pal.sidebarGlass.b, 1) }
                }
                Rectangle { visible: !sidebar.floating; anchors.right: parent.right; width: 1; height: parent.height; color: pal.sep }

                // Hidden Liquid Glass capture: wallpaper and live windows in monitor coordinates.
                Loader {
                    id: sbLd
                    parent: frame
                    anchors.fill: parent
                    z: -60
                    active: root.settingsGlass && (prefsWindow.visible || settingsCaptureRelease.running)
                    readonly property real pillM: 64                    // backdrop margin around the window (refraction reach)
                    sourceComponent: Item {
                        id: sbg
                        readonly property real m: sbLd.pillM
                        readonly property var pillSrc: pillSes          // exposed for the back / forward pill (ids inside don't escape)
                        Item {
                            id: prefsBackdrop
                            parent: frame
                            x: -sbg.m; y: -sbg.m
                            z: -100
                            width: frame.width + 2 * sbg.m
                            height: frame.height + 2 * sbg.m
                            Rectangle { anchors.fill: parent; color: "#141418" }
                            Image {
                                x: sbg.m - prefsGlassGeo.x
                                y: sbg.m - prefsGlassGeo.y
                                width: prefsGlassGeo.mw; height: prefsGlassGeo.mh
                                source: root.fileUrl(root.wallpaperFor(prefsGlassGeo.mon))
                                sourceSize.width: prefsGlassGeo.mw
                                fillMode: Image.PreserveAspectCrop
                                asynchronous: true; smooth: true
                            }
                            LiveWall {
                                x: sbg.m - prefsGlassGeo.x
                                y: sbg.m - prefsGlassGeo.y
                                width: prefsGlassGeo.mw; height: prefsGlassGeo.mh
                                video: root.bar ? root.bar.glassVideo : ""
                                live: root.glassLive && prefsWindow.visible
                                paused: !!root.bar && root.bar.gaming
                            }
                            ListModel { id: prefsWindowModel }
                            Repeater {
                                model: prefsWindowModel
                                delegate: Item {
                                    id: prefsWindowCapture
                                    required property string addr
                                    required property real wx
                                    required property real wy
                                    required property real ww
                                    required property real wh
                                    required property real wz
                                    required property bool gone
                                    x: wx; y: wy; width: ww; height: wh; z: wz
                                    visible: !gone
                                    readonly property var tl: {
                                        if (!root.hub || gone) return null;
                                        var tick = root.hub.tlTick;
                                        return root.hub.tlFor(addr);
                                    }
                                    GlassCapture {
                                        id: prefsWindowCaptureView
                                        anchors.fill: parent
                                        placeholder: pal.dark ? "#1e1e20" : "#f2f2f7"
                                        glassOn: prefsWindow.visible
                                        want: (!gone && prefsWindow.visible && !(root.hub && root.hub.storm)) ? prefsWindowCapture.tl : null
                                        readonly property bool canRun: prefsWindow.visible
                                            && !(root.hub && root.hub.captureQuiet)
                                            && !(root.hub && root.hub.glassHold)
                                            && !(root.bar && root.bar.gaming)
                                        wantLive: root.glassLive && canRun
                                        onHeldChanged: if (held !== null && canRun) firstFrame.restart()
                                        Timer {
                                            id: firstFrame
                                            interval: 90
                                            onTriggered: if (prefsWindowCaptureView.armed && prefsWindowCaptureView.canRun
                                                              && !prefsWindowCaptureView.wantLive) prefsWindowCaptureView.snap()
                                        }
                                        Timer {
                                            interval: 250
                                            repeat: true
                                            running: prefsWindowCaptureView.canRun && !prefsWindowCaptureView.wantLive
                                                     && prefsWindowCaptureView.armed
                                            onTriggered: prefsWindowCaptureView.snap()
                                        }
                                    }
                                }
                            }
                            function syncWindowCaptures() {
                                var monitors = root.hub ? (root.hub.monData || []) : [];
                                var monitor = null;
                                for (var i = 0; i < monitors.length; i++) {
                                    if (monitors[i].name === prefsGlassGeo.mon) { monitor = monitors[i]; break; }
                                }
                                if (!monitor) return;
                                var workspaces = [monitor.activeWorkspace ? monitor.activeWorkspace.id : -999];
                                if (monitor.specialWorkspace && monitor.specialWorkspace.id !== 0)
                                    workspaces.push(monitor.specialWorkspace.id);
                                var scale = Math.max(0.01, root.uiS);
                                var want = {};
                                var clients = root.glassClients || [];
                                for (var c = 0; c < clients.length; c++) {
                                    var client = clients[c];
                                    if (!client || !client.mapped || client.hidden || client.title === prefsWindow.title
                                            || client.monitor !== monitor.id || !client.workspace || !client.at || !client.size
                                            || workspaces.indexOf(client.workspace.id) < 0) continue;
                                    var x = (client.at[0] - monitor.x) / scale;
                                    var y = (client.at[1] - monitor.y) / scale;
                                    var w = client.size[0] / scale;
                                    var h = client.size[1] / scale;
                                    if (x + w <= prefsGlassGeo.x - sbg.m || x >= prefsGlassGeo.x + frame.width + sbg.m
                                            || y + h <= prefsGlassGeo.y - sbg.m || y >= prefsGlassGeo.y + frame.height + sbg.m) continue;
                                    want[client.address] = {
                                        addr: client.address,
                                        wx: x + sbg.m - prefsGlassGeo.x,
                                        wy: y + sbg.m - prefsGlassGeo.y,
                                        ww: w,
                                        wh: h,
                                        wz: client.floating ? 100 - Math.min(Number(client.focusHistoryID || 0), 90) : 0,
                                        gone: false
                                    };
                                }
                                for (var j = prefsWindowModel.count - 1; j >= 0; j--) {
                                    var address = prefsWindowModel.get(j).addr;
                                    if (want[address] === undefined) {
                                        if (!prefsWindowModel.get(j).gone) {
                                            prefsWindowModel.setProperty(j, "gone", true);
                                            sweep.restart();
                                        }
                                    }
                                    else { prefsWindowModel.set(j, want[address]); delete want[address]; }
                                }
                                for (var address in want) prefsWindowModel.append(want[address]);
                            }
                            Timer {
                                id: sweep
                                interval: 600
                                onTriggered: {
                                    for (var i = prefsWindowModel.count - 1; i >= 0; i--)
                                        if (prefsWindowModel.get(i).gone) prefsWindowModel.remove(i);
                                }
                            }
                            Connections {
                                target: root
                                function onGlassClientsChanged() { prefsBackdrop.syncWindowCaptures(); }
                            }
                            Connections {
                                target: root.hub
                                function onMonDataChanged() { prefsBackdrop.syncWindowCaptures(); }
                            }
                            Component.onCompleted: syncWindowCaptures()
                        }
                        ShaderEffectSource {
                            id: pillSes
                            sourceItem: prefsBackdrop
                            hideSource: true
                            live: true
                            mipmap: true
                            visible: false
                            textureSize: Qt.size(Math.round(prefsBackdrop.width / 2), Math.round(prefsBackdrop.height / 2))
                        }
                    }
                }

                // traffic lights
                Item {
                    id: lights
                    x: 17; y: 14
                    width: 58; height: 14
                    Row {
                        scale: 0.93; transformOrigin: Item.TopLeft      // a touch smaller
                        spacing: 8
                        Repeater {
                            model: [
                                { c: "#FF5F57", g: "\u00D7", on: true },
                                { c: "#FEBC2E", g: "\u2212", on: false },     // minimize: not available (greyed out)
                                { c: "#28C840", g: "↗", on: true }
                            ]
                            delegate: Rectangle {
                                required property var modelData
                                width: 14; height: 14; radius: 7
                                color: (modelData.on && (prefsWindow.active || lightsMa.containsMouse))
                                       ? modelData.c : pal.lightOff
                                border.width: 1
                                border.color: pal.lightBorder(modelData.on && (prefsWindow.active || lightsMa.containsMouse), modelData.c)
                                Canvas {
                                    anchors.fill: parent
                                    visible: lightsMa.containsMouse && parent.modelData.on
                                    onVisibleChanged: if (visible) requestPaint()
                                    onPaint: {
                                        var ctx = getContext("2d");
                                        ctx.clearRect(0, 0, width, height);
                                        if (parent.modelData.g === "\u00D7") {
                                            ctx.strokeStyle = "rgba(0,0,0,0.58)";
                                            ctx.lineWidth = 1.1;
                                            ctx.lineCap = "round";
                                            ctx.beginPath();
                                            ctx.moveTo(4.9, 4.9); ctx.lineTo(9.1, 9.1);
                                            ctx.moveTo(9.1, 4.9); ctx.lineTo(4.9, 9.1);
                                            ctx.stroke();
                                        } else if (parent.modelData.g === "\u2212") {
                                            ctx.strokeStyle = "rgba(0,0,0,0.58)";
                                            ctx.lineWidth = 1.2;
                                            ctx.lineCap = "round";
                                            ctx.beginPath();
                                            ctx.moveTo(3.5, 7.0); ctx.lineTo(10.5, 7.0);
                                            ctx.stroke();
                                        } else if (parent.modelData.g === "↗") {
                                            ctx.fillStyle = "rgba(0,0,0,0.58)";
                                            ctx.beginPath();
                                            ctx.moveTo(6, 4); ctx.lineTo(10, 4); ctx.lineTo(10, 8);
                                            ctx.closePath();
                                            ctx.fill();
                                            ctx.beginPath();
                                            ctx.moveTo(8, 10); ctx.lineTo(4, 10); ctx.lineTo(4, 6);
                                            ctx.closePath();
                                            ctx.fill();
                                        }
                                    }
                                }
                            }
                        }
                    }
                    MouseArea {
                        id: lightsMa
                        anchors.fill: parent
                        hoverEnabled: true
                        onClicked: mouse => {
                            if (mouse.x < 22) prefsWindow.visible = false;
                            else if (mouse.x < 44) { }      // minimize is greyed out and does nothing
                            else if (mouse.x < 58) {
                                if (prefsWindow.visibility === Window.FullScreen) prefsWindow.showNormal();
                                else prefsWindow.showFullScreen();
                            }
                        }
                    }
                }

                // search field
                Item {
                    id: search
                    y: 50
                    property real pressAmount: 0
                    readonly property bool engaged: searchInput.activeFocus || searchHover.hovered || pressAmount > 0
                    x: engaged ? 8 : 12
                    width: parent.width - (engaged ? 16 : 24)
                    height: engaged ? 36 : 32
                    z: engaged ? 2 : 0
                    Behavior on x { NumberAnimation { duration: 260; easing.type: Easing.OutQuint } }
                    Behavior on width { NumberAnimation { duration: 320; easing.type: Easing.OutQuint } }
                    Behavior on height { NumberAnimation { duration: 320; easing.type: Easing.OutQuint } }
                    Behavior on pressAmount {
                        NumberAnimation { duration: search.pressAmount > 0 ? 70 : 300; easing.type: Easing.OutQuint }
                    }
                    SequentialAnimation {
                        id: searchTapPulse
                        PropertyAction { target: search; property: "pressAmount"; value: 1 }
                        PauseAnimation { duration: 90 }
                        PropertyAction { target: search; property: "pressAmount"; value: 0 }
                    }
                    transform: Scale {
                        origin.x: search.width / 2
                        origin.y: search.height / 2
                        xScale: 1 + 0.045 * search.pressAmount
                        yScale: 1 - 0.14 * search.pressAmount
                    }
                    GlassSlab {
                        anchors.fill: parent
                        cornerR: height / 2
                        src: sbLd.item ? sbLd.item.pillSrc : null
                        srcSize: Qt.size(frame.width + 2 * sbLd.pillM, frame.height + 2 * sbLd.pillM)
                        origin: {
                            var pos = search.mapToItem(frame, 0, 0);
                            return Qt.point(pos.x + sbLd.pillM, pos.y + sbLd.pillM);
                        }
                        glass: root.settingsGlass
                        shaderUrl: root.glassShaderUrl
                        dark: pal.dark
                        baseColor: pal.dark ? "#3C3C40" : "#FBFBFD"
                        thickness: 18
                        strengthMul: 0.65
                        liquid: root.glassLiquid
                        rim: root.glassRim * 0.25
                        grain: root.glassGrain
                        tint: 0.22
                        blurPx: 3
                        shadowAmt: 0.25
                        onFailed: root.glassState = "failed"
                    }
                    Rectangle {
                        anchors.fill: parent
                        z: 1
                        radius: parent.height / 2
                        color: pal.dark ? Qt.rgba(0.78, 0.78, 0.80, 0.10) : Qt.rgba(1, 1, 1, 0.12)
                    }
                    Rectangle {   // capsule highlight and focus rim
                        anchors.fill: parent
                        z: 2
                        radius: parent.height / 2
                        color: "transparent"
                        border.width: 1
                        border.color: pal.dark
                            ? Qt.rgba(1, 1, 1, searchInput.activeFocus ? 0.34 : 0.20)
                            : Qt.rgba(0, 0, 0, searchInput.activeFocus ? 0.18 : 0.10)
                    }
                    MouseArea {
                        z: 2
                        anchors.fill: parent
                        acceptedButtons: Qt.LeftButton
                        onPressed: { searchTapPulse.stop(); search.pressAmount = 1; }
                        onReleased: search.pressAmount = 0
                        onCanceled: search.pressAmount = 0
                        onClicked: { searchInput.forceActiveFocus(); searchTapPulse.restart(); }
                    }
                    WGlyph {
                        z: 3
                        x: 8
                        anchors.verticalCenter: parent.verticalCenter
                        width: 15; height: 15
                        kind: "search"
                        color: pal.text3
                    }
                    TextInput {
                        id: searchInput
                        z: 3
                        x: 30
                        width: parent.width - (searchClear.visible ? 64 : 54)
                        anchors.verticalCenter: parent.verticalCenter
                        focus: false
                        clip: true
                        selectByMouse: true
                        color: pal.text
                        selectionColor: pal.textHighlight
                        font.family: root.fontForWeight(Font.Normal, pal.fam)
                        font.pixelSize: 13
                        onTextChanged: prefsWindow.query = text
                    }
                    Text {
                        z: 3
                        x: 30
                        anchors.verticalCenter: parent.verticalCenter
                        visible: searchInput.text === ""
                        text: I18n.tr("Search")
                        color: pal.text3
                        font.family: root.fontForWeight(Font.Normal, pal.fam)
                        font.pixelSize: 13
                    }
                    Rectangle {   // clear button
                        id: searchClear
                        z: 4
                        visible: searchInput.text !== ""
                        anchors.right: parent.right
                        anchors.rightMargin: 12
                        anchors.verticalCenter: parent.verticalCenter
                        width: 14; height: 14; radius: 7
                        color: pal.text3
                        Text {
                            anchors.centerIn: parent
                            anchors.verticalCenterOffset: -0.5
                            text: "\u00D7"
                            color: pal.sidebar
                            font.family: Fonts.forWeight(Font.Bold, pal.fam); font.pixelSize: 12
                            font.bold: true
                        }
                        MouseArea { anchors.fill: parent; onClicked: searchInput.text = "" }
                    }
                    HoverHandler { id: searchHover }
                    TapHandler {
                        id: searchTouch
                        margin: 4
                        onPressedChanged: {
                            if (pressed) { searchTapPulse.stop(); search.pressAmount = 1; }
                            else search.pressAmount = 0;
                        }
                        onTapped: { searchInput.forceActiveFocus(); searchTapPulse.restart(); }
                        onCanceled: search.pressAmount = 0
                    }
                }

                // account card (macOS: your name + picture at the top of the sidebar) → Users & Groups
                Rectangle {
                    id: acct
                    x: 10; y: 90; width: parent.width - 20; height: 52; radius: 10
                    visible: prefsWindow.query === ""
                    readonly property int idx: { for (var i = 0; i < prefsWindow.panes.length; i++) if (prefsWindow.panes[i].id === "users") return i; return 0; }
                    color: prefsWindow.cur === idx ? (prefsWindow.active ? pal.accent : pal.selInactive) : (acctMa.containsMouse ? pal.hover : "transparent")
                    Item {
                        id: acctPic
                        x: 6; anchors.verticalCenter: parent.verticalCenter; width: 38; height: 38
                        Item { id: acctMask; anchors.fill: parent; visible: false; layer.enabled: true; Rectangle { anchors.fill: parent; radius: width / 2; color: "black" } }
                        Rectangle { anchors.fill: parent; radius: width / 2; color: pal.ctrl }
                        Image {
                            anchors.fill: parent; source: "file://" + Quickshell.env("HOME") + "/.face"; sourceSize: Qt.size(96, 96)
                            fillMode: Image.PreserveAspectCrop; cache: false
                            layer.enabled: true; layer.effect: MultiEffect { maskEnabled: true; maskSource: acctMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                        }
                    }
                    Column {
                        x: 52; anchors.verticalCenter: parent.verticalCenter
                        Text { text: root.userName; color: prefsWindow.cur === acct.idx && prefsWindow.active ? "white" : pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 13; font.weight: Font.DemiBold }
                        Text { text: I18n.tr("Local Account"); color: prefsWindow.cur === acct.idx && prefsWindow.active ? Qt.rgba(1, 1, 1, 0.8) : pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11 }
                    }
                    MouseArea { id: acctMa; anchors.fill: parent; hoverEnabled: true; onClicked: prefsWindow.go(acct.idx) }
                }

                // pane list (scrolls; sections separated by a gap, like System Settings)
                // feather: the list dissolves at the top / bottom edge wherever more rows are hidden beyond it
                Item {
                    id: navFeather
                    visible: false; layer.enabled: true
                    width: navFlick.width; height: navFlick.height
                    readonly property real size: 26
                    readonly property real topFade: Math.max(0, Math.min(1, navFlick.contentY / 18))
                    readonly property real bottomFade: Math.max(0, Math.min(1, (navFlick.contentHeight - navFlick.height - navFlick.contentY) / 18))
                    Rectangle {
                        anchors.fill: parent
                        gradient: Gradient {
                            GradientStop { position: 0.0; color: Qt.rgba(0, 0, 0, 1 - navFeather.topFade) }
                            GradientStop { position: Math.min(0.49, navFeather.size / Math.max(1, navFeather.height)); color: "black" }
                            GradientStop { position: Math.max(0.51, 1 - navFeather.size / Math.max(1, navFeather.height)); color: "black" }
                            GradientStop { position: 1.0; color: Qt.rgba(0, 0, 0, 1 - navFeather.bottomFade) }
                        }
                    }
                }
                Flickable {
                    id: navFlick
                    layer.enabled: true
                    layer.effect: MultiEffect { maskEnabled: true; maskSource: navFeather }
                    x: 10; y: acct.visible ? 150 : 92
                    width: parent.width - 20
                    height: parent.height - y - 8
                    contentHeight: navCol.height
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds
                Column {
                    id: navCol
                    width: parent.width
                    spacing: 2

                    Repeater {
                        model: prefsWindow.filtered
                        delegate: Item {
                            id: navItem
                            required property int modelData
                            required property int index
                            readonly property bool gap: index > 0 && prefsWindow.panes[prefsWindow.filtered[index - 1]].sec !== prefsWindow.panes[modelData].sec
                            width: parent.width
                            height: 34 + (gap ? 12 : 0)
                        Rectangle {
                            id: navRow
                            readonly property int modelData: navItem.modelData
                            readonly property var p: prefsWindow.panes[modelData]
                            readonly property bool sel: prefsWindow.cur === modelData
                            y: navItem.gap ? 12 : 0
                            width: parent.width
                            height: 34
                            radius: 8
                            color: sel ? (prefsWindow.active ? pal.accent : pal.selInactive)
                                       : (navMa.containsMouse ? pal.hover : "transparent")

                            SGlyph {

                                fam: pal.fam
                                x: 8
                                anchors.verticalCenter: parent.verticalCenter
                                kind: navRow.p.glyph || ""
                                wg: navRow.p.wg || ""
                                c1: navRow.p.c1
                                c2: navRow.p.c2
                            }
                            Text {
                                x: 42
                                anchors.verticalCenter: parent.verticalCenter
                                text: I18n.tr(navRow.p.name)
                                color: (navRow.sel && prefsWindow.active) ? "white" : pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam)
                                font.pixelSize: 14
                            }
                            MouseArea {
                                id: navMa
                                anchors.fill: parent
                                hoverEnabled: true
                                onClicked: prefsWindow.go(navRow.modelData)
                            }
                        }
                        }
                    }

                    Text {
                        visible: prefsWindow.filtered.length === 0
                        width: parent.width
                        topPadding: 14
                        horizontalAlignment: Text.AlignHCenter
                        text: I18n.tr("No Results")
                        color: pal.text2
                        font.family: root.fontForWeight(Font.Normal, pal.fam)
                        font.pixelSize: 12
                    }
                }
                }
            }

            // Backdrop for the < > pill: the Settings window itself (page colour, the sidebar edge and the page scrolling under the
            // toolbar), grabbed as one picture. The pill refracts this, never the wallpaper.
            Item {
                id: pillBack
                parent: frame
                z: -100
                readonly property real m: 64
                x: header.x + navPill.x - m; y: header.y + navPill.y - m
                width: navPill.width + 2 * m; height: navPill.height + 2 * m
                Rectangle { anchors.fill: parent; color: pal.contentSolid }
                Rectangle { x: 0; y: 0; width: Math.max(0, sidebar.x + sidebar.width - pillBack.x); height: parent.height; color: pal.sidebar }
                Rectangle { x: Math.max(0, sidebar.x + sidebar.width - pillBack.x); y: 0; width: 1; height: parent.height; color: pal.sep }
                ShaderEffectSource {
                    x: flick.x - pillBack.x; y: flick.y - pillBack.y
                    width: Math.max(1, parent.width - x); height: Math.max(1, parent.height - y)
                    sourceItem: flick
                    sourceRect: Qt.rect(0, 0, width, height)
                    live: true
                }
            }
            ShaderEffectSource { id: pillSes; sourceItem: pillBack; hideSource: true; live: true; mipmap: true; visible: false }

            // ───────── toolbar ─────────
            Item {
                id: header
                z: 6
                x: sidebar.x + sidebar.width + 1
                width: parent.width - sidebar.x - sidebar.width - 2
                height: 52
                GlassSlab {                         // Liquid Glass pill behind the back / forward buttons
                    id: navPill
                    x: 8
                    anchors.verticalCenter: parent.verticalCenter
                    width: 66; height: 36
                    cornerR: 18
                    glass: root.settingsGlass
                    shaderUrl: root.glassShaderUrl
                    dark: pal.dark
                    // refracts the Settings window itself (pillBack below), never the wallpaper
                    src: pillSes
                    srcSize: Qt.size(pillBack.width, pillBack.height)
                    origin: Qt.point(pillBack.m, pillBack.m)
                    baseColor: pal.dark ? "#3C3C40" : "#FBFBFD"
                    blurPx: 6                              // more blur behind the < > pill (was 1.5)
                    thickness: 14; strengthMul: 0.6        // same glass as the Control Center buttons
                    liquid: root.glassLiquid
                    rim: root.glassRim * 0.25
                    grain: root.glassGrain
                    tint: root.glassOpacity
                    shadowAmt: 0; flatInner: 1
                    onFailed: root.glassState = "failed"
                    // Control Center border: thin, brighter shade of the wallpaper colour, fading at top-right / bottom-left
                    CornerBorder {
                        z: 2; anchors.fill: parent
                        cornerR: 18; dark: pal.dark
                        tint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
                        amount: 1; lineW: 0.8
                    }
                }

                Row {
                    x: 14
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: 2
                    Repeater {
                        model: [ { g: "\u2039", dir: -1 }, { g: "\u203A", dir: 1 } ]
                        delegate: Item {
                            id: navBtn
                            required property var modelData
                            readonly property bool ok: modelData.dir < 0 ? prefsWindow.backStack.length > 0
                                                                           : prefsWindow.fwdStack.length > 0
                            width: 26; height: 28
                            Text {
                                anchors.centerIn: parent
                                anchors.verticalCenterOffset: -2
                                text: navBtn.modelData.g
                                font.family: Fonts.forWeight(Font.Normal, pal.fam); font.pixelSize: 28
                                color: navBtn.ok ? pal.text : pal.text3
                                opacity: navBtn.ok ? 1 : 0.5
                                scale: (navBtn.ok && navMa.pressed) ? 0.86 : 1
                                Behavior on scale { NumberAnimation { duration: 230; easing.type: Easing.OutBack; easing.overshoot: 3.2 } }
                            }
                            MouseArea {
                                id: navMa
                                anchors.fill: parent
                                hoverEnabled: true
                                enabled: navBtn.ok
                                onClicked: {
                                    if (navBtn.modelData.dir < 0) prefsWindow.back();
                                    else prefsWindow.forward();
                                }
                            }
                        }
                    }
                }
                Text {
                    x: 90
                    anchors.verticalCenter: parent.verticalCenter
                    text: I18n.tr(prefsWindow.panes[prefsWindow.cur].name)
                    color: pal.text
                    font.family: root.fontForWeight(Font.DemiBold, pal.fam)
                    font.pixelSize: 15
                    font.weight: Font.DemiBold
                }
            }

            // ───────── scrolling content ─────────
            Flickable {
                id: flick
                x: sidebar.x + sidebar.width + 1
                y: 1
                width: parent.width - sidebar.x - sidebar.width - 2
                height: parent.height - 2
                contentWidth: width
                contentHeight: paneLoader.height + 36 + 52
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                flickableDirection: Flickable.VerticalFlick

                Loader {
                    id: paneLoader
                    // nothing of Settings stays built while the window is closed
                    active: prefsWindow.visible
                    x: 22
                    y: 58
                    width: flick.width - 44
                    sourceComponent: ({
                        wifi: paneWifi, bluetooth: paneBt, network: paneNetwork, battery: paneBattery,
                        general: paneGeneral, appearance: paneAppearance, siri: paneSiri, controlcenter: paneCC, dock: paneDesktopDock,
                        displays: paneDisplays, menubar: paneMenuBar, wallpaper: paneWallpaper,
                        notifications: paneNotif, sound: paneSound, focus: paneFocus, screentime: paneScreenTime,
                        widgets: paneWidgets, lockscreen: paneLock, users: paneUsers, keyboard: paneKeyboard, mouse: paneMouse, trackpad: paneTrackpad,
                        apps: paneApps, about: paneAbout
                    })[prefsWindow.panes[prefsWindow.cur].id]
                    onLoaded: fadeIn.restart()
                }
            }
            // Tahoe-style scroll-under blur: what slides up under the toolbar is blurred, and the blur melts away below it
            // (FeatherBlur.qml). It re-draws the page; the page itself keeps scrolling and clicking as before.
            FeatherBlur {
                z: 1
                x: flick.x; y: flick.y; width: flick.width; height: flick.height
                target: flick
                topHold: 36                  // height of the fully blurred band
                topDepth: 22                 // short, soft fade-out
                radiusScale: 1.4
                blurMax: 32
                topAmount: Math.max(0, Math.min(1, flick.contentY / 18))
            }
            Rectangle {   // thin overlay scrollbar
                visible: flick.contentHeight > flick.height + 1
                x: frame.width - 8
                y: 52 + flick.visibleArea.yPosition * (flick.height - 52)
                width: 4
                height: Math.max(28, flick.visibleArea.heightRatio * (flick.height - 52))
                radius: 2
                color: pal.text3
                opacity: flick.moving ? 1 : 0
                Behavior on opacity { NumberAnimation { duration: 300 } }
            }
        }

        // ═════════════ PANES ═════════════
        
        // ── Apple Intelligence & Siri ──
        Component {
            id: paneSiri
            Column {
                spacing: 10

                // ── HEADER HERO BANNER ──
                Rectangle {
                    width: parent.width
                    height: 80
                    radius: 22
                    color: pal.card
                    border.width: 1
                    border.color: pal.cardBorder

                    Row {
                        anchors.fill: parent
                        anchors.margins: 16
                        spacing: 16

                        SiriOrb {
                            active: prefsWindow.visible
                            width: 48; height: 48
                            anchors.verticalCenter: parent.verticalCenter
                            isProcessing: true
                        }

                        Column {
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 3

                            Text {
                                text: I18n.tr("Apple Intelligence & Siri")
                                color: pal.text
                                font.family: root.fontForWeight(Font.Bold, pal.fam)
                                font.pixelSize: 17
                                font.weight: Font.Bold
                            }

                            Text {
                                text: I18n.tr("Supercharge your Linux desktop with Siri voice assistant & Gemini AI")
                                color: pal.text2
                                font.family: root.fontForWeight(Font.Normal, pal.fam)
                                font.pixelSize: 12
                            }
                        }
                    }
                }

                // ── SECTION 1: SYSTEM CONTROLS ──
                SCard {
                    t: pal

                    SRow {
                        t: pal
                        title: I18n.tr("Apple Intelligence & Siri")
                        subtitle: I18n.tr("Enable voice assistant and Type to Siri floating pill")
                        SSwitch {
                            t: pal
                            checked: siriBackend.siriEnabled
                            onToggled: v => {
                                siriBackend.siriEnabled = v;
                                siriBackend.saveSettings();
                                siriBackend.syncWakeWordDaemon();
                            }
                        }
                    }

                    SRow {
                        t: pal
                        title: I18n.tr("Listen for \"Hey Siri\"")
                        subtitle: I18n.tr("Offline wake word detection via background daemon")
                        SSwitch {
                            t: pal
                            checked: siriBackend.wakeWordEnabled
                            onToggled: v => {
                                siriBackend.wakeWordEnabled = v;
                                siriBackend.saveSettings();
                                siriBackend.syncWakeWordDaemon();
                            }
                        }
                    }

                    SRow {
                        t: pal
                        title: I18n.tr("Live Voice Streaming")
                        subtitle: I18n.tr("Show input pill and stream transcribed voice commands in real time")
                        SSwitch {
                            t: pal
                            checked: siriBackend.liveVoiceStreaming
                            onToggled: v => { siriBackend.liveVoiceStreaming = v; siriBackend.saveSettings(); }
                        }
                    }
                }

                // ── SECTION 2: VOICE & SPEECH ──
                SLabel {
                    t: pal
                    header: true
                    text: I18n.tr("Voice & Speech")
                }

                SCard {
                    t: pal

                    // Siri Voice Selector (Dropdown)
                    SRow {
                        t: pal
                        title: I18n.tr("Siri Voice")
                        subtitle: I18n.tr("Select speaker timbre and accent")
                        SPopUp {
                            t: pal
                            model: siriBackend.voiceOptions.map(function(v) { return v.label; })
                            current: {
                                for (var i = 0; i < siriBackend.voiceOptions.length; i++) {
                                    if (siriBackend.voiceOptions[i].id === siriBackend.ttsVoiceEn) return i;
                                }
                                return 0;
                            }
                            onPicked: idx => {
                                var chosen = siriBackend.voiceOptions[idx].id;
                                siriBackend.ttsVoiceEn = chosen;
                                siriBackend.voice = chosen;
                                siriBackend.saveSettings();
                            }
                        }
                    }

                    // Speech Rate (WPM) Slider with Test Voice Button
                    SRow {
                        t: pal
                        title: I18n.tr("Speech Rate")
                        subtitle: siriBackend.speechRate + " WPM (" + (siriBackend.speechRate < 150 ? I18n.tr("Slow") : (siriBackend.speechRate > 185 ? I18n.tr("Fast") : I18n.tr("Normal"))) + ")"
                        Row {
                            spacing: 10
                            height: 26

                            SSlider {
                                t: pal
                                anchors.verticalCenter: parent.verticalCenter
                                from: 130
                                to: 220
                                stepSize: 5
                                value: siriBackend.speechRate
                                resetValue: 165
                                leftLabel: I18n.tr("Slow")
                                rightLabel: I18n.tr("Fast")
                                onMoved: v => {
                                    siriBackend.speechRate = Math.round(v);
                                    siriBackend.saveSettings();
                                }
                            }

                            SButton {
                                t: pal
                                anchors.verticalCenter: parent.verticalCenter
                                text: siriBackend.testVoiceProc.speaking ? "..." : I18n.tr("Test Voice")
                                onClicked: siriBackend.runVoiceTest()
                            }
                        }
                    }
                }

                // ── RESPONSES ──
                SLabel {
                    t: pal
                    header: true
                    text: I18n.tr("Responses")
                }

                SCard {
                    t: pal

                    SRow {
                        t: pal
                        title: I18n.tr("Preferred Response Type")
                        subtitle: I18n.tr("Siri will speak responses when you speak to Siri.")
                        SPopUp {
                            t: pal
                            model: [I18n.tr("Spoken Response"), I18n.tr("Silent Response")]
                            current: siriBackend.preferredResponseType === "silent" ? 1 : 0
                            onPicked: idx => {
                                siriBackend.preferredResponseType = idx === 1 ? "silent" : "spoken";
                                siriBackend.saveSettings();
                            }
                        }
                    }
                }

                // ── SECTION 3: VISUAL EFFECTS ──
                SLabel {
                    t: pal
                    header: true
                    text: I18n.tr("Visual Effects")
                }

                SCard {
                    t: pal

                    SRow {
                        t: pal
                        title: I18n.tr("Edge Glow Intensity")
                        subtitle: I18n.tr("Width and brightness of screen border wave: ") + Math.round(siriBackend.edgeGlowIntensity * 100) + "%"
                        SSlider {
                            t: pal
                            from: 0.2
                            to: 1.5
                            stepSize: 0.05
                            value: siriBackend.edgeGlowIntensity
                            resetValue: 1.0
                            leftLabel: "20%"
                            rightLabel: "150%"
                            onMoved: v => {
                                siriBackend.edgeGlowIntensity = v;
                                siriBackend.saveSettings();
                            }
                        }
                    }
                }

                // ── SECTION 4: VISUAL INTELLIGENCE ──
                SLabel {
                    t: pal
                    header: true
                    text: I18n.tr("Visual Intelligence")
                }

                SCard {
                    t: pal

                    SRow {
                        t: pal
                        title: I18n.tr("Enable Visual Intelligence")
                        subtitle: I18n.tr("Use the screenshot selection shortcut to ask about images")
                        SSwitch {
                            t: pal
                            checked: siriBackend.visualIntelligenceEnabled
                            onToggled: v => { siriBackend.visualIntelligenceEnabled = v; siriBackend.saveSettings(); }
                        }
                    }

                    SRow {
                        t: pal
                        enabled: siriBackend.visualIntelligenceEnabled
                        title: I18n.tr("Select Text")
                        subtitle: I18n.tr("Offer OCR word selection when readable text is found")
                        SSwitch {
                            t: pal
                            checked: siriBackend.visualTextSelectionEnabled
                            onToggled: v => { siriBackend.visualTextSelectionEnabled = v; siriBackend.saveSettings(); }
                        }
                    }

                    SRow {
                        t: pal
                        enabled: siriBackend.visualIntelligenceEnabled
                        title: I18n.tr("Image Search Provider")
                        subtitle: I18n.tr("Choose where selected images open for visual search")
                        SPopUp {
                            t: pal
                            model: siriBackend.visualSearchProviders.map(function(p) { return p.label; })
                            current: {
                                for (var i = 0; i < siriBackend.visualSearchProviders.length; i++)
                                    if (siriBackend.visualSearchProviders[i].id === siriBackend.visualSearchProvider) return i;
                                return 0;
                            }
                            onPicked: idx => {
                                siriBackend.visualSearchProvider = siriBackend.visualSearchProviders[idx].id;
                                siriBackend.saveSettings();
                            }
                        }
                    }

                    SRow {
                        t: pal
                        enabled: siriBackend.visualIntelligenceEnabled
                        title: I18n.tr("Show Image in Siri Chat")
                        subtitle: I18n.tr("Display the selected crop as your message")
                        SSwitch {
                            t: pal
                            checked: siriBackend.visualImageInChat
                            onToggled: v => { siriBackend.visualImageInChat = v; siriBackend.saveSettings(); }
                        }
                    }

                    SRow {
                        t: pal
                        enabled: siriBackend.visualIntelligenceEnabled
                        title: I18n.tr("Visual Model")
                        subtitle: I18n.tr("Use the Siri model or choose a separate Gemini model for images")
                        SPopUp {
                            t: pal
                            model: [I18n.tr("Use Siri Model")].concat(siriBackend.geminiModels.map(function(m) { return m.label; }))
                            current: {
                                if (siriBackend.visualModel === "") return 0;
                                for (var i = 0; i < siriBackend.geminiModels.length; i++)
                                    if (siriBackend.geminiModels[i].id === siriBackend.visualModel) return i + 1;
                                return 0;
                            }
                            onPicked: idx => {
                                siriBackend.visualModel = idx === 0 ? "" : siriBackend.geminiModels[idx - 1].id;
                                siriBackend.saveSettings();
                            }
                        }
                    }

                    SRow {
                        t: pal
                        enabled: siriBackend.visualIntelligenceEnabled
                        title: I18n.tr("Delete Image After Response")
                        subtitle: I18n.tr("Remove the temporary image after Siri finishes responding")
                        SSwitch {
                            t: pal
                            checked: siriBackend.deleteVisualImageAfterResponse
                            onToggled: v => { siriBackend.deleteVisualImageAfterResponse = v; siriBackend.saveSettings(); }
                        }
                    }
                }

                // ── SECTION 5: INTELLIGENCE ENGINE (GEMINI AI) ──
                SLabel {
                    t: pal
                    header: true
                    text: I18n.tr("Intelligence Engine")
                }

                SCard {
                    t: pal

                    // Gemini Model (Moved from dual buttons to Dropdown)
                    SRow {
                        t: pal
                        title: I18n.tr("Gemini AI Model")
                        subtitle: I18n.tr("Google Generative AI engine for intelligent responses")
                        SPopUp {
                            t: pal
                            model: siriBackend.geminiModels.map(function(m) { return m.label; })
                            current: {
                                for (var i = 0; i < siriBackend.geminiModels.length; i++) {
                                    if (siriBackend.geminiModels[i].id === siriBackend.geminiModel) return i;
                                }
                                return 0;
                            }
                            onPicked: idx => {
                                siriBackend.geminiModel = siriBackend.geminiModels[idx].id;
                                siriBackend.saveSettings();
                            }
                        }
                    }

                    // API Key Input Row
                    SRow {
                        t: pal
                        title: I18n.tr("Gemini API Key")
                        subtitle: siriBackend.testApiProc.statusMsg !== "" ? siriBackend.testApiProc.statusMsg : I18n.tr("Required for queries and voice reasoning")
                        Row {
                            spacing: 8
                            height: 26

                            Rectangle {
                                width: 170
                                height: 26
                                anchors.verticalCenter: parent.verticalCenter
                                radius: 6
                                color: pal.field
                                border.width: 1
                                border.color: pal.cardBorder
                                clip: true

                                TextInput {
                                    id: keyInput
                                    anchors.fill: parent
                                    anchors.leftMargin: 8
                                    anchors.rightMargin: 8
                                    verticalAlignment: TextInput.AlignVCenter
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                    color: pal.text
                                    echoMode: TextInput.Password
                                    text: siriBackend.apiKey
                                    onTextChanged: {
                                        siriBackend.apiKey = text;
                                        siriBackend.saveApiKeyImmediately();
                                    }
                                }
                            }

                            SButton {
                                t: pal
                                anchors.verticalCenter: parent.verticalCenter
                                text: siriBackend.testApiProc.testing ? "..." : I18n.tr("Test Key")
                                onClicked: siriBackend.runApiTest()
                            }
                        }
                    }
                }

                SLabel {
                    t: pal
                    text: I18n.tr("Get a free Gemini API key from Google AI Studio at ai.google.dev")
                }
            }
        }

        // ── General ──
        Component {
            id: paneGeneral
            Column {
                spacing: 10

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Language")
                        subtitle: I18n.tr("Automatic follows the system language")
                        SSegmented {
                            t: pal
                            readonly property var codes: ["auto", "en", "ru", "es"]
                            model: ["Automatic", "English", "Русский", "Español"]
                            segWidth: 88
                            current: codes.indexOf(root.bar ? root.bar.language : "auto")
                            onPicked: i => { if (root.bar) root.bar.language = codes[i]; }
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Shell") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Dock")
                        subtitle: I18n.tr("Show the Dock at the bottom of the screen")
                        SSwitch { t: pal; checked: root.dockEnabled; onToggled: v => root.dockEnabled = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Menu Bar")
                        subtitle: I18n.tr("Show the panel at the top of the screen. Spotlight, Control Center and the calendar belong to it.")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.barEnabled : true
                            onToggled: v => { if (root.bar) root.bar.barEnabled = v; }
                        }
                    }
                }
                SLabel {
                    t: pal
                    text: I18n.tr("If you turn both off, reopen this window with:  qs -c shell27 ipc call settings open")
                }

                Item {
                    id: updateHero
                    width: parent.width
                    height: 98
                    property real animTime: 0
                    FrameAnimation {
                        running: prefsWindow.visible
                        onTriggered: {
                            updateHero.animTime += 0.016;
                            if (updateHero.animTime > 10000) updateHero.animTime = 0;
                        }
                    }
                    ShaderEffect {
                        anchors.fill: parent
                        fragmentShader: Qt.resolvedUrl("../shaders/waterflow.frag.qsb")
                        property vector2d itemSize: Qt.vector2d(width, height)
                        property real u_time: updateHero.animTime
                        property real borderRadius: 20
                    }
                    Rectangle {
                        anchors.fill: parent
                        radius: 20
                        color: "transparent"
                        border.width: 1
                        border.color: Qt.rgba(1, 1, 1, 0.28)
                    }
                    Row {
                        anchors.left: parent.left
                        anchors.leftMargin: 18
                        anchors.verticalCenter: parent.verticalCenter
                        spacing: 16
                        Image {
                            width: 58; height: 58
                            anchors.verticalCenter: parent.verticalCenter
                            source: Qt.resolvedUrl("../assets/shell27-logo.svg")
                            fillMode: Image.PreserveAspectFit
                            smooth: true
                        }
                        Column {
                            anchors.verticalCenter: parent.verticalCenter
                            spacing: 4
                            Text { text: "shell27"; color: "white"; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 18; font.weight: Font.DemiBold }
                            Text { text: "System Software"; color: Qt.rgba(1, 1, 1, 0.76); font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12 }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Software Update")
                        subtitle: !root.bar ? ""
                                  : root.bar.updateChecking ? I18n.tr("Checking for updates…")
                                  : root.bar.updateState === "available" ? I18n.tr("New update ") + root.bar.updateVersion
                                  : root.bar.updateState === "uptodate" ? I18n.tr("shell27 is fully up to date.")
                                  : root.bar.updateState === "error" ? I18n.tr("Couldn't check for updates")
                                  : ""
                        Row {
                            spacing: 8
                            SButton {
                                t: pal
                                visible: root.bar && root.bar.updateState === "available"
                                text: I18n.tr("Update")
                                onClicked: { if (root.bar) root.bar.openUpdateLink(); }
                            }
                            SButton {
                                t: pal
                                opacity: root.bar && root.bar.updateChecking ? 0.5 : 1
                                text: I18n.tr("Check for updates")
                                onClicked: { if (root.bar && !root.bar.updateChecking) root.bar.checkForUpdates(false); }
                            }
                        }
                    }
                }

            }
        }

        // ── Menu Bar ──
        Component {
            id: paneMenuBar
            Column {
                spacing: 10

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Menu Bar style")
                        subtitle: (root.bar && root.bar.barStyle === "liquid" && root.bar.glassState === "failed")
                                  ? I18n.tr("Liquid Glass couldn't start (install qt6-shadertools)")
                                  : I18n.tr("Style of the menus and popovers")
                        SSegmented {
                            t: pal
                            model: ["Normal Blur", "Apple Liquid Glass"]
                            segWidth: 128
                            current: (root.bar && root.bar.barStyle === "liquid") ? 1 : 0
                            onPicked: i => { if (root.bar) root.bar.barStyle = (i === 1 ? "liquid" : "blur"); }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Menu Bar appearance")
                        subtitle: I18n.tr("Auto adapts to the wallpaper; Light or Dark forces the menu bar palette")
                        SSegmented {
                            t: pal
                            model: ["Auto", "Light", "Dark"]
                            segWidth: 62
                            current: !root.bar || root.bar.barAppearance === "auto" ? 0 : (root.bar.barAppearance === "light" ? 1 : 2)
                            onPicked: i => { if (root.bar) root.bar.barAppearance = ["auto", "light", "dark"][i]; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Liquid Glass bar")
                        subtitle: I18n.tr("The menu bar strip itself is Liquid Glass, refracting the wallpaper and windows under it (needs Apple Liquid Glass style)")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.barGlass : true
                            onToggled: v => { if (root.bar) root.bar.barGlass = v; }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Menu Bar size")
                        subtitle: I18n.tr("Scales the bar, its widgets, the menus and the Control Center; the left and right groups stay tucked into the screen corners")
                        SSlider {
                            t: pal; from: 18; to: 48; stepSize: 1
                            value: root.bar ? root.bar.barHeight : 28
                            leftLabel: I18n.tr("Compact"); rightLabel: I18n.tr("Large")
                            resetValue: 28
                            onMoved: v => { if (root.bar) root.bar.barHeight = Math.round(v); }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Automatic scaling")
                        subtitle: I18n.tr("Shrinks the menu bar, its menus, Spotlight, Control Center and the Settings / About windows on screens smaller than 1920\u00d71080")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.uiScaleAuto : true
                            onToggled: v => { if (root.bar) root.bar.uiScaleAuto = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("UI scale")
                        subtitle: I18n.tr("Your own multiplier, applied on top of automatic scaling (") + Math.round((root.bar ? root.bar.uiScale : 1) * 100) + "%)"
                        // The scale is applied only when the knob is released: applying it while dragging resizes this very window
                        // under the pointer. While held, the knob follows the pointer through `pend` only.
                        SSlider {
                            id: scaleSlider
                            property real pend: 1
                            t: pal; from: 0.5; to: 1.25; stepSize: 0.05
                            resetValue: 1.0
                            value: pressed ? pend : (root.bar ? root.bar.uiScaleManual : 1)
                            leftLabel: I18n.tr("Smaller"); rightLabel: I18n.tr("Larger")
                            onMoved: v => {
                                var r = Math.round(v * 100) / 100;
                                if (pressed) pend = r;
                                else if (root.bar) root.bar.uiScaleManual = r;     // e.g. "Reset to default"
                            }
                            onReleased: { if (root.bar) root.bar.uiScaleManual = Math.round(pend * 100) / 100; }
                        }
                    }
                }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Menu Bar logo")
                        subtitle: I18n.tr("Choose the Arch mark, Apple logo, or a custom image")
                        SSegmented {
                            t: pal
                            model: ["Arch", "Apple", "Custom"]
                            segWidth: 68
                            current: !root.bar || root.bar.barLogoMode === "arch" ? 0 : (root.bar.barLogoMode === "apple" ? 1 : 2)
                            onPicked: i => {
                                if (root.bar) root.bar.barLogoMode = ["arch", "apple", "custom"][i];
                            }
                        }
                    }
                    SRow {
                        t: pal
                        visible: root.bar && root.bar.barLogoMode === "custom"
                        title: I18n.tr("Custom image path")
                        subtitle: I18n.tr("Enter a local image path (PNG, SVG, or other supported format)")
                        Row {
                            spacing: 8
                            Rectangle {
                                width: 210; height: 26; radius: 6
                                color: pal.ctrl
                                border.width: 1
                                border.color: pal.cardBorder
                                TextInput {
                                    id: barLogoPathInput
                                    anchors.fill: parent
                                    anchors.leftMargin: 8; anchors.rightMargin: 8
                                    verticalAlignment: TextInput.AlignVCenter
                                    clip: true
                                    selectByMouse: true
                                    color: pal.text
                                    selectionColor: pal.textHighlight
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                    text: root.bar ? root.bar.barCustomLogoPath : ""
                                    onTextEdited: { if (root.bar) root.bar.barCustomLogoPath = text; }
                                    Connections {
                                        target: root.bar
                                        function onBarCustomLogoPathChanged() {
                                            if (root.bar && barLogoPathInput.text !== root.bar.barCustomLogoPath)
                                                barLogoPathInput.text = root.bar.barCustomLogoPath;
                                        }
                                    }
                                }
                                Text {
                                    visible: barLogoPathInput.text === ""
                                    x: 8
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: "~/Pictures/logo.png"
                                    color: pal.text3
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                }
                            }
                            SButton {
                                t: pal; text: I18n.tr("Clear")
                                onClicked: { if (root.bar) root.bar.barCustomLogoPath = ""; }
                            }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Bar background")
                        subtitle: I18n.tr("A separate layer (macbarbg) so Hyprland can blur it. Needs: layerrule = blur, macbarbg")
                        SSlider {
                            t: pal
                            from: 0; to: 0.6; stepSize: 0.01
                            value: root.bar ? root.bar.barBgOpacity : 0.10
                            leftLabel: I18n.tr("Hidden"); rightLabel: I18n.tr("Tinted")
                            resetValue: 0.10
                            onMoved: v => { if (root.bar) root.bar.barBgOpacity = v; }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("24-hour clock")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.use24h : false
                            onToggled: v => { if (root.bar) root.bar.use24h = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show date")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.showDate : false
                            onToggled: v => { if (root.bar) root.bar.showDate = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show seconds")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.showSeconds : false
                            onToggled: v => { if (root.bar) root.bar.showSeconds = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Week starts on Monday")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.weekStartsMonday : false
                            onToggled: v => { if (root.bar) root.bar.weekStartsMonday = v; }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Battery percentage")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.showBatteryPercent : false
                            onToggled: v => { if (root.bar) root.bar.showBatteryPercent = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Real-time glass")
                        subtitle: I18n.tr("Keep window captures live so popovers, Spotlight and the Dock open on current pixels. Turn off to save GPU.")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.glassRealtime : true
                            onToggled: v => { if (root.bar) root.bar.glassRealtime = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Animated wallpaper in glass")
                        subtitle: I18n.tr("Play the animated wallpaper inside the Liquid Glass in real time. Off by default: the glass refracts a still frame and uses no video memory.")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.liveWallGlass : false
                            onToggled: v => { if (root.bar) root.bar.liveWallGlass = v; }
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Top Bar Widgets") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Apple menu")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("appleMenu") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("appleMenu", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Audio & Comms Hub")
                        subtitle: I18n.tr("Wireless earbuds, noise control, equalizer, 360\u00b0 audio, and Discord voice controls")
                        SSwitch { t: pal; checked: root.bar ? root.bar.showAudioHub : true; onToggled: v => { if (root.bar) root.bar.showAudioHub = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Application menus")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("appMenus") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("appMenus", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Workspace switcher")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("workspaces") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("workspaces", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("System tray")
                        SSwitch { t: pal; checked: root.bar ? root.bar.showTray : true; onToggled: v => { if (root.bar) root.bar.showTray = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Collapse the system tray behind an arrow")
                        SSwitch { t: pal; checked: root.bar ? root.bar.trayCollapse : false; onToggled: v => { if (root.bar) root.bar.trayCollapse = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Siri")
                        subtitle: I18n.tr("Show the classic Siri shortcut in the menu bar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("siri") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("siri", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("AirDrop")
                        subtitle: I18n.tr("Show nearby sharing in the menu bar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("airdrop") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("airdrop", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Reminders")
                        subtitle: I18n.tr("Show your open reminders in the menu bar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("reminders") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("reminders", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("System Monitor")
                        subtitle: I18n.tr("Show CPU, memory and other live system stats in the menu bar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("cpuRam") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("cpuRam", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Volume")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("volume") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("volume", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Bluetooth")
                        subtitle: I18n.tr("Show the Bluetooth status icon, even while Bluetooth is off")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("bluetooth") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("bluetooth", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Lock indicators")
                        subtitle: I18n.tr("Show Caps, Num and Scroll Lock state in the menu bar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("lockIndicators") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("lockIndicators", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Keyboard layout")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("keyboard") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("keyboard", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Notifications")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("notifications") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("notifications", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Wi-Fi and network")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("wifi") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("wifi", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Spotlight search")
                        SSwitch { t: pal; checked: root.bar ? root.bar.showSearch : true; onToggled: v => { if (root.bar) root.bar.showSearch = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Privacy indicators")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("privacy") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("privacy", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Control Center")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("controlCenter") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("controlCenter", v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Clock and calendar")
                        SSwitch { t: pal; checked: root.bar ? root.bar.barWidgetEnabled("clock") : true; onToggled: v => { if (root.bar) root.bar.setBarWidget("clock", v); } }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Keep clipboard history")
                        subtitle: I18n.tr("Spotlight \u2192 Clipboard (needs wl-clipboard and cliphist). Turn off to stop recording what you copy")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.clipHistory : false
                            onToggled: v => { if (root.bar) root.bar.clipHistory = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Paste after choosing")
                        subtitle: I18n.tr("Insert the chosen clipboard entry or emoji into the focused app (Shift+Return only copies)")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.clipAutoPaste : false
                            onToggled: v => { if (root.bar) root.bar.clipAutoPaste = v; }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Screenshots") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Save to a folder")
                        subtitle: I18n.tr("Press Print to select an area. Turn off to only copy it to the clipboard")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.screenshotSave : true
                            onToggled: v => { if (root.bar) root.bar.screenshotSave = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Save location")
                        subtitle: I18n.tr("Leave empty to save on the Desktop")
                        Row {
                            spacing: 8
                            Rectangle {
                                width: 200; height: 24; radius: 6
                                color: pal.ctrl
                                border.width: 1
                                border.color: pal.cardBorder
                                TextInput {
                                    id: shotDirInput
                                    anchors.fill: parent
                                    anchors.leftMargin: 8; anchors.rightMargin: 8
                                    verticalAlignment: TextInput.AlignVCenter
                                    clip: true
                                    selectByMouse: true
                                    color: pal.text
                                    selectionColor: pal.textHighlight
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                    text: root.bar ? root.bar.screenshotDir : ""
                                    onTextEdited: { if (root.bar) root.bar.screenshotDir = text; }
                                }
                                Text {
                                    visible: shotDirInput.text === ""
                                    x: 8
                                    anchors.verticalCenter: parent.verticalCenter
                                    text: "~/Pictures/Screenshots"
                                    color: pal.text3
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                }
                            }
                            SButton { t: pal; text: I18n.tr("Choose\u2026"); onClicked: shotPick.running = true }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Quick folders")
                        SSegmented {
                            t: pal
                            property var dirs: ["~/Pictures/Screenshots", "~/Pictures", "~/Desktop", "~/Downloads"]
                            model: ["Screenshots", "Pictures", "Desktop", "Downloads"]
                            segWidth: 84
                            current: {
                                var d = root.bar ? root.bar.screenshotDir.replace(/\/+$/, "") : "";
                                return dirs.indexOf(d === "" ? dirs[0] : d);
                            }
                            onPicked: i => { if (root.bar) root.bar.screenshotDir = dirs[i]; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Copy to clipboard")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.screenshotClipboard : true
                            onToggled: v => { if (root.bar) root.bar.screenshotClipboard = v; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show a notification")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.screenshotNotify : true
                            onToggled: v => { if (root.bar) root.bar.screenshotNotify = v; }
                        }
                    }
                }
                SLabel {
                    t: pal
                    text: I18n.tr("Bind the Print key:  bind = , Print, exec, qs -c shell27 ipc call screenshot region.  Choose\u2026 needs zenity, kdialog or yad; otherwise type the path. Screenshots need grim.")
                }
                Process {
                    id: shotPick
                    command: ["sh", "-c",
                        "if command -v zenity >/dev/null 2>&1; then zenity --file-selection --directory --title='Screenshot folder' 2>/dev/null; "
                        + "elif command -v kdialog >/dev/null 2>&1; then kdialog --getexistingdirectory \"$HOME\" 2>/dev/null; "
                        + "elif command -v yad >/dev/null 2>&1; then yad --file --directory --title='Screenshot folder' 2>/dev/null; fi"]
                    stdout: StdioCollector {
                        onStreamFinished: {
                            var d = text.trim();
                            if (d !== "" && root.bar) root.bar.screenshotDir = d;
                        }
                    }
                }
                SLabel {
                    t: pal
                    text: I18n.tr("Accent color, appearance and font are in Appearance. Commands (terminal, launcher, files, clipboard) can be edited in ~/.config/macbar/settings.json.")
                }
            }
        }

        // ── Dock ──
        Component {
            id: paneDock
            Column {
                id: dockPaneCol
                spacing: 10
                property int livePreviewSize: root.iconSize
                Connections {
                    target: root
                    function onIconSizeChanged() {
                        if (!sizeSlider.pressed) dockPaneCol.livePreviewSize = root.iconSize;
                    }
                }
                Timer {
                    id: iconSizeApplyTimer
                    interval: 120
                    onTriggered: root.iconSize = dockPaneCol.livePreviewSize
                }

                // live preview
                Rectangle {
                    id: pv
                    width: parent.width
                    height: Math.max(72, base * (root.magnificationEnabled ? root.magnification : 1)
                        + 8 + root.margin * previewUnit + 7 * previewUnit)
                    radius: 10
                    clip: true
                    border.width: 1
                    border.color: pal.cardBorder
                    color: root.dockDark ? "#161618" : "#d8d8dc"
                    Image {
                        id: previewWallpaper
                        anchors.fill: parent
                        source: root.fileUrl(root.wallpaperFor(root.monitor || root.monitorPrimary))
                        sourceSize: Qt.size(640, 320)
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                        smooth: true
                        visible: status === Image.Ready
                        onStatusChanged: if (status === Image.Ready) Qt.callLater(previewBackdrop.scheduleUpdate)
                    }
                    readonly property var apps: root.items.filter(function (i) {
                        return i.kind === "app" && !i.special;
                    }).slice(0, 6)
                    readonly property real rowUnits: {
                        var count = apps.length;
                        var mid = Math.min(2, count - 1);
                        var units = count + Math.max(0, count - 1) * root.spacing / Math.max(1, dockPaneCol.livePreviewSize);
                        if (root.magnificationEnabled) {
                            for (var i = 0; i < count; i++) {
                                var d = Math.abs(i - mid);
                                var f = d === 0 ? 1 : (d === 1 ? 0.5 : (d === 2 ? 0.12 : 0));
                                units += (root.magnification - 1) * f;
                            }
                        }
                        return Math.max(1, units);
                    }
                    readonly property real base: Math.min(dockPaneCol.livePreviewSize * 0.45, 50,
                        Math.max(24, (width - 32) / rowUnits))
                    readonly property real previewUnit: base / Math.max(1, dockPaneCol.livePreviewSize)
                    readonly property real previewSpacing: root.spacing * base / Math.max(1, dockPaneCol.livePreviewSize)
                    readonly property real blurPad: 24
                    Rectangle {
                        anchors.fill: parent
                        color: root.dockDark ? Qt.rgba(0.02, 0.02, 0.03, 0.24) : Qt.rgba(1, 1, 1, 0.12)
                    }

                    Rectangle {
                        id: pbar
                        anchors.horizontalCenter: parent.horizontalCenter
                        anchors.bottom: parent.bottom
                        anchors.bottomMargin: Math.max(1, root.margin * pv.previewUnit)
                        width: prow.width + 16 * pv.previewUnit
                        height: pv.base + 14 * pv.previewUnit
                        radius: root.cornerRadius * pv.previewUnit
                        clip: true
                        color: "transparent"
                        MultiEffect {
                            x: -pv.blurPad
                            y: -pv.blurPad
                            width: parent.width + 2 * pv.blurPad
                            height: parent.height + 2 * pv.blurPad
                            source: previewBackdrop
                            autoPaddingEnabled: false
                            blurEnabled: true
                            blurMax: 32
                            blur: Math.min(1.0, root.glassBlur / 32)
                            maskEnabled: true
                            maskSource: glassMask
                        }
                        Rectangle {
                            anchors.fill: parent
                            radius: parent.radius
                            color: root.dockDark ? Qt.rgba(0.10, 0.10, 0.11, root.glassOpacity)
                                                 : Qt.rgba(1, 1, 1, root.glassOpacity * 0.55)
                            border.width: 1
                            border.color: root.dockDark ? Qt.rgba(1, 1, 1, 0.18) : Qt.rgba(1, 1, 1, 0.45)
                        }
                        Rectangle {
                            id: glassMask
                            anchors.fill: parent
                            radius: parent.radius
                            color: "white"
                            visible: false
                            layer.enabled: true
                        }
                    }
                    ShaderEffectSource {
                        id: previewBackdrop
                        sourceItem: previewWallpaper
                        width: pbar.width + 2 * pv.blurPad
                        height: pbar.height + 2 * pv.blurPad
                        sourceRect: Qt.rect(pbar.x - pv.blurPad, pbar.y - pv.blurPad, width, height)
                        textureSize: Qt.size(Math.max(1, Math.round(width * 1.5)), Math.max(1, Math.round(height * 1.5)))
                        live: false
                        hideSource: false
                        visible: false
                        Component.onCompleted: Qt.callLater(scheduleUpdate)
                    }
                    Connections {
                        target: pbar
                        function onXChanged() { previewBackdrop.scheduleUpdate(); }
                        function onYChanged() { previewBackdrop.scheduleUpdate(); }
                        function onWidthChanged() { previewBackdrop.scheduleUpdate(); }
                        function onHeightChanged() { previewBackdrop.scheduleUpdate(); }
                    }
                    Row {
                        id: prow
                        anchors.horizontalCenter: pbar.horizontalCenter
                        anchors.bottom: pbar.bottom
                        anchors.bottomMargin: 7 * pv.previewUnit
                        spacing: pv.previewSpacing
                        Repeater {
                            model: pv.apps
                            delegate: Item {
                                id: pi
                                required property var modelData
                                required property int index
                                readonly property real previewScale: root.magnificationEnabled
                                    ? 1 + (root.magnification - 1) * f : 1
                                width: pv.base * previewScale
                                height: pv.base
                                readonly property real artScale: root.iconArtScale(modelData)
                                readonly property int mid: Math.min(2, pv.apps.length - 1)
                                readonly property int d: Math.abs(index - mid)
                                readonly property real f: d === 0 ? 1 : (d === 1 ? 0.5 : (d === 2 ? 0.12 : 0))
                                Image {
                                    id: pimg
                                    width: pv.base * root.iconScale * pi.artScale
                                    height: width
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    anchors.bottom: parent.bottom
                                    visible: !root.iconTile
                                    source: root.iconTile ? "" : root.iconSrc(pi.modelData.icon)
                                    sourceSize: Qt.size(192, 192)
                                    fillMode: Image.PreserveAspectFit
                                    smooth: true
                                    mipmap: true
                                }
                                IconTile {
                                    width: pv.base
                                    height: pv.base
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    anchors.bottom: parent.bottom
                                    visible: root.iconTile
                                    source: root.iconSrc(pi.modelData.icon)
                                    iconScale: root.iconScale * pi.artScale
                                    corner: root.iconCorner
                                    power: root.iconPower
                                    edge: root.iconEdge
                                    rim: root.iconRim
                                    tint: root.iconTint
                                    tintStrength: root.iconTintStrength
                                    tintColor: root.iconTintColor
                                    active: root.iconTile
                                    transformOrigin: Item.Bottom
                                    scale: pi.previewScale
                                }
                                MultiEffect {
                                    visible: !root.iconTile
                                    anchors.fill: pimg
                                    source: pimg
                                    saturation: root.iconTint ? -0.75 * root.iconTintStrength : 0.0
                                    colorization: root.iconTint ? 1.0 * root.iconTintStrength : 0.0
                                    brightness: root.iconTint ? 0.14 * root.iconTintStrength : 0.0
                                    contrast: root.iconTint ? 0.04 * root.iconTintStrength : 0.0
                                    colorizationColor: root.iconTintColor
                                    transformOrigin: Item.Bottom
                                    scale: pi.previewScale
                                }
                            }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Size")
                        SSlider {
                            id: sizeSlider
                            t: pal
                            glass: false
                            from: 32; to: 128; stepSize: 1
                            value: dockPaneCol.livePreviewSize
                            leftLabel: I18n.tr("Small"); rightLabel: I18n.tr("Large")
                            resetValue: 52
                            onMoved: v => {
                                dockPaneCol.livePreviewSize = Math.round(v);
                                iconSizeApplyTimer.restart();
                            }
                            onReleased: {
                                iconSizeApplyTimer.stop();
                                root.iconSize = dockPaneCol.livePreviewSize;
                            }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Magnification")
                        subtitle: I18n.tr("Enlarge icons as the pointer moves over them")
                        SSwitch {
                            t: pal
                            checked: root.magnificationEnabled
                            onToggled: v => root.magnificationEnabled = v
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Magnification amount")
                        opacity: root.magnificationEnabled ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.magnificationEnabled
                            from: 1.1; to: 2.5; stepSize: 0.05
                            value: root.magnification
                            leftLabel: I18n.tr("Min"); rightLabel: I18n.tr("Max")
                            resetValue: 1.7
                            onMoved: v => root.magnification = v
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Icon Tint") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Tint Dock icons")
                        subtitle: I18n.tr("Re-colours every icon with one colour. Works with any icon pack.")
                        SSwitch { t: pal; checked: root.iconTint; onToggled: v => root.iconTint = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Colour")
                        opacity: root.iconTint ? 1 : 0.45
                        Row {
                            spacing: 6
                            Repeater {
                                model: root.tintChoices
                                delegate: Rectangle {
                                    required property var modelData
                                    width: 18; height: 18; radius: 9
                                    color: modelData.c
                                    border.width: String(root.iconTintColor).toLowerCase() === modelData.c ? 2 : 1
                                    border.color: String(root.iconTintColor).toLowerCase() === modelData.c ? pal.text : pal.cardBorder
                                    MouseArea { anchors.fill: parent; enabled: root.iconTint; onClicked: root.iconTintColor = parent.modelData.c }
                                }
                            }
                            Rectangle {
                                width: 74; height: 22; radius: 6
                                color: pal.ctrl
                                border.width: 1
                                border.color: pal.cardBorder
                                TextInput {
                                    anchors.fill: parent
                                    anchors.leftMargin: 7; anchors.rightMargin: 7
                                    verticalAlignment: TextInput.AlignVCenter
                                    clip: true
                                    selectByMouse: true
                                    enabled: root.iconTint
                                    maximumLength: 7
                                    color: pal.text
                                    selectionColor: pal.textHighlight
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                    text: root.iconTintColor
                                    onEditingFinished: { if (/^#[0-9a-fA-F]{6}$/.test(text)) root.iconTintColor = text.toLowerCase(); else text = root.iconTintColor; }
                                }
                            }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Strength")
                        subtitle: I18n.tr("Lower values keep some of the original icon colours")
                        opacity: root.iconTint ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.iconTint
                            from: 0.1; to: 1.0; stepSize: 0.05
                            value: root.iconTintStrength
                            leftLabel: I18n.tr("Subtle"); rightLabel: I18n.tr("Full")
                            resetValue: 1.0
                            onMoved: v => root.iconTintStrength = Math.round(v * 100) / 100
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Unified icon grid")
                        subtitle: I18n.tr("Sizes every icon to the same grid")
                        SSwitch { t: pal; checked: root.iconTile; onToggled: v => root.iconTile = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Shape")
                        opacity: root.iconTile ? 1 : 0.45
                        SSegmented {
                            t: pal
                            enabled: root.iconTile
                            property var ids: ["rounded", "squircle"]
                            model: [I18n.tr("Rounded"), I18n.tr("Squircle")]
                            segWidth: 80
                            current: ids.indexOf(root.iconShape)
                            onPicked: i => root.iconShape = ids[i]
                        }
                    }
                    SRow {
                        t: pal
                        visible: root.iconShape === "rounded"
                        title: I18n.tr("Shape roundness")
                        opacity: root.iconTile ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.iconTile
                            from: 0; to: 0.5; stepSize: 0.005
                            value: root.iconCorner
                            leftLabel: I18n.tr("Square"); rightLabel: I18n.tr("Circle")
                            resetValue: 0.245
                            onMoved: v => root.iconCorner = v
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Icon fill")
                        subtitle: I18n.tr("How much of its cell each icon fills")
                        opacity: root.iconTile ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.iconTile
                            from: 0.5; to: 1.2; stepSize: 0.01
                            value: root.iconScale
                            leftLabel: I18n.tr("Less"); rightLabel: I18n.tr("More")
                            resetValue: 1
                            onMoved: v => root.iconScale = v
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Edge light")
                        subtitle: I18n.tr("A thin light along the edge of every icon")
                        opacity: root.iconTile ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.iconTile
                            from: 0; to: 2; stepSize: 0.05
                            value: root.iconRim
                            leftLabel: I18n.tr("Off"); rightLabel: I18n.tr("Strong")
                            resetValue: 1
                            onMoved: v => root.iconRim = v
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Edge smoothness")
                        subtitle: I18n.tr("How softly the edge of every icon fades")
                        opacity: root.iconTile ? 1 : 0.45
                        SSlider {
                            t: pal
                            enabled: root.iconTile
                            from: 0.5; to: 3; stepSize: 0.1
                            value: root.iconEdge
                            leftLabel: I18n.tr("Sharp"); rightLabel: I18n.tr("Soft")
                            resetValue: 2
                            onMoved: v => root.iconEdge = v
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Icon spacing")
                        SSlider {
                            t: pal
                            from: 0; to: 20; stepSize: 1
                            value: root.spacing
                            leftLabel: I18n.tr("Tight"); rightLabel: I18n.tr("Loose")
                            resetValue: 6
                            onMoved: v => root.spacing = Math.round(v)
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Distance from screen edge")
                        SSlider {
                            t: pal
                            from: 0; to: 40; stepSize: 1
                            value: root.margin
                            leftLabel: I18n.tr("Flush"); rightLabel: I18n.tr("Floating")
                            resetValue: 6
                            onMoved: v => root.margin = Math.round(v)
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Corner radius")
                        SSlider {
                            t: pal
                            from: 0; to: 32; stepSize: 1
                            value: root.cornerRadius
                            leftLabel: I18n.tr("Square"); rightLabel: I18n.tr("Round")
                            resetValue: 18
                            onMoved: v => root.cornerRadius = Math.round(v)
                        }
                    }
                }
                SLabel { t: pal; text: I18n.tr("Changes apply to the Dock immediately.") }
            }
        }

        // ── Appearance ──
        Component {
            id: paneAppearance
            Column {
                spacing: 10
                Component.onCompleted: root.startGlass()

                SCard {
                    t: pal
                    Item {
                        width: parent.width
                        height: 88
                        Text {
                            x: 14; y: 14
                            text: I18n.tr("Appearance")
                            color: pal.text
                            font.family: root.fontForWeight(Font.DemiBold, pal.fam)
                            font.pixelSize: 16
                            font.weight: Font.DemiBold
                        }
                        Row {
                            anchors.right: parent.right
                            anchors.rightMargin: 14
                            y: 5
                            spacing: 14
                            SThemeTile {
                                t: pal; label: I18n.tr("Light"); dark: false
                                selected: root.appearanceMode === "light"
                                onClicked: root.setAppearance("light")
                            }
                            SThemeTile {
                                t: pal; label: I18n.tr("Dark"); dark: true
                                selected: root.appearanceMode === "dark"
                                onClicked: root.setAppearance("dark")
                            }
                            SThemeTile {
                                t: pal; label: I18n.tr("Auto"); split: true
                                selected: root.appearanceMode === "auto"
                                onClicked: root.setAppearance("auto")
                            }
                        }
                        Rectangle {
                            x: 14; y: parent.height - 1
                            width: parent.width - 28; height: 1
                            color: pal.sep
                        }
                    }
                    Item {
                        id: glassPlay
                        width: parent.width
                        height: (root.glassControlsSplit
                                 ? splitGlassControls.y + splitGlassControls.height
                                 : blendSliderRow.y + blendSliderRow.height) + 14
                        Text {
                            x: 14; y: 20
                            width: previewScene.x - 28
                            text: I18n.tr("Liquid Glass")
                            color: pal.text
                            wrapMode: Text.WordWrap
                            font.family: root.fontForWeight(Font.DemiBold, pal.fam)
                            font.pixelSize: 16
                            font.weight: Font.DemiBold
                        }
                        Text {
                            x: 14; y: 51
                            width: previewScene.x - 28
                            text: I18n.tr("Less blur and more refraction on the left; more blur and less refraction on the right")
                            color: pal.text2
                            wrapMode: Text.WordWrap
                            font.family: root.fontForWeight(Font.Normal, pal.fam)
                            font.pixelSize: 12
                        }
                        Item {
                            id: previewScene
                            x: Math.max(130, Math.round(parent.width * 0.39))
                            y: 14
                            width: Math.min(340, parent.width - x - 14)
                            height: Math.min(210, Math.max(150, width * 0.62))
                            clip: true
                            Item {
                                id: previewBackdrop
                                anchors.fill: parent
                                layer.enabled: true
                                layer.effect: MultiEffect {
                                    maskEnabled: true
                                    maskSource: previewMask
                                    maskThresholdMin: 0.5
                                    maskSpreadAtMin: 1.0
                                }
                                Image {
                                    id: previewImage
                                    anchors.fill: parent
                                    source: Qt.resolvedUrl("../assets/apple-park-preview.jpg")
                                    fillMode: Image.PreserveAspectCrop
                                    horizontalAlignment: Image.AlignRight
                                    asynchronous: String(source).indexOf("image://") !== 0; smooth: true; mipmap: true
                                    onStatusChanged: if (status === Image.Ready) previewTexture.scheduleUpdate()
                                }
                                Item {
                                    id: previewMask
                                    anchors.fill: parent
                                    visible: false
                                    layer.enabled: true
                                    Rectangle { anchors.fill: parent; radius: 18; color: "white" }
                                }
                            }
                            ShaderEffectSource {
                                id: previewTexture
                                sourceItem: previewBackdrop
                                live: false; mipmap: true; visible: false
                                textureSize: Qt.size(Math.max(1, Math.round(previewScene.width)), Math.max(1, Math.round(previewScene.height)))
                            }
                            Row {
                                x: 12; y: 12; spacing: 8
                                Item {
                                    id: glassActionGroup
                                    width: 85; height: 45
                                    GlassSlab {
                                        anchors.fill: parent
                                        src: previewTexture
                                        srcSize: Qt.size(previewScene.width, previewScene.height)
                                        origin: glassActionGroup.mapToItem(previewScene, 0, 0)
                                        cornerR: height / 2
                                        glass: root.settingsGlass
                                        shaderUrl: root.glassShaderUrl
                                        dark: true
                                        baseColor: "#151313"
                                        thickness: 15
                                        strengthMul: 0.82
                                        liquid: root.glassLiquid
                                        rim: root.glassRim * 0.25
                                        grain: root.glassGrain
                                        tint: 0.18
                                        blurPx: root.glassBlur / 6
                                        shadowAmt: 0.18
                                        onFailed: root.glassState = "failed"
                                    }
                                    Rectangle {
                                        anchors.fill: parent
                                        radius: parent.height / 2
                                        color: Qt.rgba(0.06, 0.05, 0.05, root.previewControlShade)
                                        border.width: 0
                                    }
                                    Row {
                                        width: 82; height: parent.height
                                        anchors.centerIn: parent
                                        spacing: 2
                                        GlassPlayControl {
                                            width: 40
                                            t: pal; symbol: "share"; glyphTint: "#E8E8EC"; grouped: true
                                            backdrop: previewTexture
                                            backdropSize: Qt.size(previewScene.width, previewScene.height)
                                            backdropOrigin: mapToItem(previewScene, 0, 0)
                                        }
                                        GlassPlayControl {
                                            width: 40
                                            t: pal; symbol: "more"; glyphTint: "#E8E8EC"; grouped: true
                                            backdrop: previewTexture
                                            backdropSize: Qt.size(previewScene.width, previewScene.height)
                                            backdropOrigin: mapToItem(previewScene, 0, 0)
                                        }
                                    }
                                }
                                GlassPlayControl {
                                    t: pal; symbol: "copy"; glyphTint: "#E8E8EC"
                                    backdrop: previewTexture
                                    backdropSize: Qt.size(previewScene.width, previewScene.height)
                                    backdropOrigin: mapToItem(previewScene, 0, 0)
                                }
                            }
                            GlassPlayControl {
                                t: pal; searchField: true
                                width: 175
                                anchors.right: parent.right; anchors.rightMargin: 7
                                y: 12
                                backdrop: previewTexture
                                backdropSize: Qt.size(previewScene.width, previewScene.height)
                                backdropOrigin: mapToItem(previewScene, 0, 0)
                                onQueryChanged: prefsWindow.glassPreviewQuery = query
                                onSubmitted: value => prefsWindow.glassPreviewQuery = value
                            }
                            Item {
                                anchors.left: parent.left
                                anchors.right: parent.right
                                anchors.bottom: parent.bottom
                                height: 58
                                clip: true
                                Rectangle {
                                    anchors.fill: parent
                                    radius: 18
                                    color: "#151313"
                                }
                                Rectangle {
                                    anchors.left: parent.left
                                    anchors.right: parent.right
                                    anchors.top: parent.top
                                    height: 18
                                    color: "#151313"
                                }
                                Text {
                                    x: 12; y: 7
                                    text: I18n.tr("Welcome to Apple Park")
                                    color: "white"
                                    font.family: root.fontForWeight(Font.DemiBold, pal.fam)
                                    font.pixelSize: 14
                                    font.weight: Font.DemiBold
                                }
                                Text {
                                    x: 12; y: 31
                                    text: I18n.tr("Cupertino, California")
                                    color: Qt.rgba(1, 1, 1, 0.76)
                                    font.family: root.fontForWeight(Font.Normal, pal.fam)
                                    font.pixelSize: 12
                                }
                            }
                        }
                        Row {
                            id: blendSliderRow
                            visible: !root.glassControlsSplit
                            x: previewScene.x
                            y: previewScene.y + previewScene.height + 8
                            width: previewScene.width
                            spacing: 5
                            GlassScaleIcon { filled: false; tint: pal.text2; background: pal.card }
                            Item {
                                id: blendSliderGroup
                                width: Math.max(90, parent.width - 48)
                                height: 31
                                SSlider {
                                    id: blendSlider
                                    t: pal
                                    width: parent.width; height: 22
                                    from: 0; to: 1; stepSize: 0.01
                                    value: root.glassBlendValue
                                    onMoved: v => root.setGlassBlend(v)
                                }
                                Repeater {
                                    model: [0.25, 0.5, 1.0]
                                    delegate: Rectangle {
                                        required property var modelData
                                        required property int index
                                        width: 5; height: 5; radius: 2.5
                                        x: blendSlider.x + blendSlider.trackX + modelData * blendSlider.trackW - width / 2
                                        y: 25
                                        color: index === 0 ? pal.accent : pal.text2
                                        MouseArea {
                                            anchors.fill: parent
                                            anchors.margins: -5
                                            cursorShape: Qt.PointingHandCursor
                                            onClicked: root.setGlassBlend(parent.modelData)
                                        }
                                    }
                                }
                            }
                            GlassScaleIcon { filled: true; tint: pal.text2; background: pal.card }
                        }
                        Column {
                    id: splitGlassControls
                    visible: root.glassControlsSplit
                    x: previewScene.x
                    y: previewScene.y + previewScene.height + 8
                    width: previewScene.width
                    spacing: 2
                    Row {
                        width: parent.width; height: 24; spacing: 8
                        Text {
                            width: 88
                            anchors.verticalCenter: parent.verticalCenter
                            text: I18n.tr("Blur")
                            color: pal.text2
                            font.family: root.fontForWeight(Font.Normal, pal.fam)
                            font.pixelSize: 12
                        }
                        SSlider {
                            t: pal; width: parent.width - 96; height: 22
                            from: 0; to: 80; stepSize: 1
                            value: root.glassBlur
                            onMoved: v => root.setLook("glassBlur", Math.round(v))
                        }
                    }
                    Row {
                        width: parent.width; height: 24; spacing: 8
                        Text {
                            width: 88
                            anchors.verticalCenter: parent.verticalCenter
                            text: I18n.tr("Liquid strength")
                            color: pal.text2
                            font.family: root.fontForWeight(Font.Normal, pal.fam)
                            font.pixelSize: 12
                        }
                        SSlider {
                            t: pal; width: parent.width - 96; height: 22
                            from: 0.5; to: 2.5; stepSize: 0.05
                            value: root.glassLiquid
                            onMoved: v => root.setLook("glassLiquid", v)
                        }
                    }
                }
                    }
                    SRow {
                        t: pal
                        visible: root.dockStyle === "liquid"
                        title: I18n.tr("Real-time glass")
                        subtitle: I18n.tr("Windows behind the Dock stream live (every frame); workspace switches, new windows and wallpaper changes show through at once")
                        SSegmented {
                            t: pal
                            model: [I18n.tr("Off"), I18n.tr("On")]
                            segWidth: 68
                            current: root.glassLive ? 1 : 0
                            onPicked: i => root.glassLive = i === 1
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Split blur and liquid strength")
                        subtitle: I18n.tr("Adjust the two Liquid Glass settings independently")
                        SSegmented {
                            t: pal
                            model: [I18n.tr("Combined"), I18n.tr("Separate")]
                            segWidth: 82
                            current: root.glassControlsSplit ? 1 : 0
                            onPicked: i => root.glassControlsSplit = i === 1
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Display") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Screen corners")
                        subtitle: I18n.tr("Hide rounded edges while a window is fullscreen")
                        SSegmented {
                            t: pal
                            segWidth: 74
                            model: [I18n.tr("Always"), I18n.tr("Disabled"), I18n.tr("Windowed")]
                            current: root.screenCornerMode === "disabled" ? 1 : (root.screenCornerMode === "windowed" ? 2 : 0)
                            onPicked: i => root.screenCornerMode = ["always", "disabled", "windowed"][i]
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Interface") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Color")
                        Row {
                            spacing: 6
                            Repeater {
                                model: root.accentChoices
                                delegate: Item {
                                    id: sw
                                    required property var modelData
                                    readonly property bool sel: String(root.accent).toLowerCase() === modelData.c.toLowerCase()
                                    width: 26; height: 26
                                    Rectangle {
                                        x: 4; y: 4
                                        width: 18; height: 18; radius: 9
                                        color: sw.modelData.c
                                        border.width: 1
                                        border.color: Qt.rgba(0, 0, 0, 0.18)
                                    }
                                    Rectangle {         // selection ring: same centre as the dot, whole pixels only
                                        x: 0; y: 0
                                        visible: sw.sel
                                        width: 26; height: 26; radius: 13
                                        color: "transparent"
                                        border.width: 2
                                        border.color: pal.text3
                                    }
                                    MouseArea {
                                        anchors.fill: parent
                                        onClicked: root.setLook("accent", sw.modelData.c)
                                    }
                                }
                            }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Text highlight color")
                        SSegmented {
                            t: pal
                            model: [I18n.tr("Automatic"), I18n.tr("Accent")]
                            segWidth: 88
                            current: root.textHighlightMode === "accent" ? 1 : 0
                            onPicked: i => root.textHighlightMode = i === 1 ? "accent" : "automatic"
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Dock style")
                        subtitle: root.dockStyle === "liquid" && root.glassState === "failed"
                                  ? I18n.tr("Liquid Glass couldn't start (install qt6-shadertools) – using Normal Blur")
                                  : (root.dockStyle === "liquid" && root.glassState === "building"
                                     ? I18n.tr("Preparing the Liquid Glass shader…")
                                     : I18n.tr("Blur of the desktop, or refracting Liquid Glass"))
                        SSegmented {
                            t: pal
                            model: ["Normal Blur", "Apple Liquid Glass"]
                            segWidth: 128
                            current: root.dockStyle === "liquid" ? 1 : 0
                            onPicked: i => root.dockStyle = (i === 1 ? "liquid" : "blur")
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Font")
                        subtitle: I18n.tr("Used for labels and menus")
                        SSegmented {
                            t: pal
                            model: ["Inter", "Open Runde", "System"]
                            segWidth: 76
                            current: root.fontFamily === "Inter" ? 0 : (root.fontFamily === "Open Runde" ? 1 : 2)
                            onPicked: i => root.setLook("fontFamily", ["Inter", "Open Runde", "sans-serif"][i])
                        }
                    }
                }
                SLabel { t: pal; text: root.dockStyle === "liquid"
                                       ? I18n.tr("Liquid Glass refracts the wallpaper and windows behind the Dock in real time. Corner radius also shapes the glass.")
                                       : I18n.tr("The blur behind the Dock comes from your Hyprland layer rule.") }
            }
        }

        // ── Behavior ──
        Component {
            id: paneBehavior
            Column {
                spacing: 10

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Automatically hide and show the Dock")
                        subtitle: root.hideMode === "smart" ? I18n.tr("Hides only while a tiled window needs the space")
                                : (root.hideMode === "always" ? "Always hidden until the pointer touches the screen edge"
                                                              : I18n.tr("Always visible and reserves screen space"))
                        SSegmented {
                            t: pal
                            model: ["Smart", "Always", "Never"]
                            segWidth: 64
                            current: root.hideMode === "smart" ? 0 : (root.hideMode === "always" ? 1 : 2)
                            onPicked: i => root.hideMode = ["smart", "always", "never"][i]
                        }
                    }
                    SRow {
                        t: pal
                        visible: root.hideMode !== "never"
                        title: I18n.tr("Hide delay")
                        SSlider {
                            t: pal
                            from: 0; to: 1500; stepSize: 50
                            value: root.hideDelay
                            leftLabel: I18n.tr("Instant"); rightLabel: "1.5 s"
                            resetValue: 450
                            onMoved: v => root.hideDelay = Math.round(v)
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Show Dock on")
                        SSegmented {
                            t: pal
                            model: ["All Displays", "Primary Only"]
                            segWidth: 96
                            current: root.monitor === "" ? 0 : 1
                            onPicked: i => {
                                if (i === 0) root.monitor = "";
                                else if (Quickshell.screens.length > 0) root.monitor = Quickshell.screens[0].name;
                            }
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Show labels")
                        subtitle: I18n.tr("Display an app's name when you hover its icon")
                        SSwitch { t: pal; checked: root.showLabels; onToggled: v => root.showLabels = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show window previews")
                        subtitle: I18n.tr("Open windows appear as live previews next to the Trash, each with its app's icon")
                        SSwitch { t: pal; checked: root.showThumbs; onToggled: v => root.showThumbs = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Live window capture")
                        subtitle: I18n.tr("Capture open windows for the previews. Turn off and the previews show the app icon instead (Liquid Glass is not affected)")
                        SSwitch { t: pal; checked: root.windowCapture; onToggled: v => root.windowCapture = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show indicators for open applications")
                        SSwitch { t: pal; checked: root.showIndicators; onToggled: v => root.showIndicators = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show open applications that are not in the Dock")
                        SSwitch { t: pal; checked: root.showRunningApps; onToggled: v => root.showRunningApps = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Animate opening applications")
                        subtitle: I18n.tr("Icons bounce while an app is launching")
                        SSwitch { t: pal; checked: root.bounceOnLaunch; onToggled: v => root.bounceOnLaunch = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show Trash in the Dock")
                        SSwitch { t: pal; checked: root.showTrash; onToggled: v => root.showTrash = v }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Windows") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Title bars with window buttons")
                        subtitle: I18n.tr("Close, minimize and full-screen buttons on every window. Drag the title bar to move a window, double-click it to zoom")
                        SSwitch {
                            t: pal
                            checked: !!(root.hub && root.hub.decor && root.hub.decor.enabled)
                            onToggled: v => { if (root.hub && root.hub.decor) root.hub.decor.enabled = v; }
                        }
                    }
                }
            }
        }

        // ── Applications ──
        Component {
            id: paneApps
            Column {
                id: appsCol
                spacing: 10
                readonly property int pinCount: root.items.filter(function (i) {
                    return i.kind === "app" && i.pinned && !i.special;
                }).length

                SLabel { t: pal; header: true; text: I18n.tr("Kept in Dock") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        visible: appsCol.pinCount === 0
                        title: I18n.tr("No apps are kept in the Dock")
                        subtitle: I18n.tr("Right-click a running app and choose Keep in Dock.")
                    }
                    Repeater {
                        model: root.items
                        delegate: SRow {
                            id: appRow
                            required property var modelData
                            t: pal
                            visible: modelData.kind === "app" && modelData.pinned === true && !modelData.special
                            title: modelData.name || ""
                            iconSource: modelData.icon ? root.iconSrc(modelData.icon) : ""
                            SButton {
                                t: pal
                                text: I18n.tr("Remove")
                                onClicked: root.togglePin(appRow.modelData)
                            }
                        }
                    }
                }
                SLabel { t: pal; text: I18n.tr("Drag icons in the Dock to reorder them. Pins are saved to ~/.config/macdock/pinned.json.") }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Reset Dock Items")
                        subtitle: I18n.tr("Go back to the default set of apps")
                        SButton { t: pal; text: I18n.tr("Reset"); onClicked: root.resetPins() }
                    }
                }
            }
        }

        // ── About ──

        // ═════════ macOS-style panes linked to the shell ═════════

        // ── Wi-Fi ──
        Component {
            id: paneWifi
            Column {
                id: wifiPane
                spacing: 10
                property string ethInfo: ""
                property string confirmForgetUuid: ""
                Timer { id: wifiConfirmReset; interval: 4000; onTriggered: wifiPane.confirmForgetUuid = "" }
                readonly property var savedNets: root.bar ? root.bar.wifiSaved : []
                function liveNetFor(saved) {
                    var nets = root.bar ? root.bar.wifiNets : [];
                    for (var i = 0; i < nets.length; i++) {
                        if (nets[i].ssid === saved.ssid || nets[i].ssid === saved.name)
                            return nets[i];
                    }
                    return null;
                }
                function isSavedSsid(ssid) {
                    for (var i = 0; i < savedNets.length; i++) {
                        if (savedNets[i].ssid === ssid || savedNets[i].name === ssid)
                            return true;
                    }
                    return false;
                }
                Component.onCompleted: { if (root.bar) root.bar.scanWifi(); ethProc.running = true; }
                Timer { interval: 4000; repeat: true; running: prefsWindow.visible; onTriggered: if (!ethProc.running) ethProc.running = true }
                Process {
                    id: ethProc
                    command: ["sh", "-c", "nmcli -t -f DEVICE,TYPE,STATE,CONNECTION dev 2>/dev/null | awk -F: '$2==\"ethernet\"' | head -1 | while IFS=: read -r d t st c; do ip=$(ip -4 -o addr show \"$d\" 2>/dev/null | awk '{print $4}' | head -1); sp=$(cat /sys/class/net/$d/speed 2>/dev/null); printf '%s\t%s\t%s\t%s\t%s' \"$d\" \"$st\" \"$c\" \"$ip\" \"$sp\"; done"]
                    stdout: StdioCollector { onStreamFinished: wifiPane.ethInfo = text.trim() }
                }
                readonly property var eth: { var f = ethInfo.split("\t"); return f.length >= 2 ? { dev: f[0], up: f[1].indexOf("connected") === 0, con: f[2] || "", ip: f[3] || "", speed: f[4] || "" } : null; }
                // Ethernet first: it's what you're actually online through when it's plugged in
                SCard {
                    t: pal
                    visible: wifiPane.eth !== null
                    SRow {
                        t: pal; title: I18n.tr("Ethernet")
                        subtitle: !wifiPane.eth ? "" : (wifiPane.eth.up
                                  ? I18n.tr("Connected") + (wifiPane.eth.ip !== "" ? " · " + wifiPane.eth.ip : "") + (parseInt(wifiPane.eth.speed) > 0 ? " · " + wifiPane.eth.speed + I18n.tr(" Mb/s") : "")
                                  : I18n.tr("Cable unplugged"))
                        Row {
                            spacing: 8
                            WGlyph { width: 18; height: 18; kind: "ethernet"; color: pal.text; anchors.verticalCenter: parent.verticalCenter }
                            Rectangle { width: 10; height: 10; radius: 5; anchors.verticalCenter: parent.verticalCenter; color: wifiPane.eth && wifiPane.eth.up ? "#30D158" : pal.text3 }
                        }
                    }
                }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Wi-Fi")
                        subtitle: !root.bar ? "" : (!root.bar.wifiOn ? I18n.tr("Off") : (root.bar.wifiSsid !== "" ? I18n.tr("Connected to ") + root.bar.wifiSsid : I18n.tr("Not connected")))
                        SSwitch { t: pal; checked: root.bar ? root.bar.wifiOn : false; onToggled: v => { if (root.bar && root.bar.wifiOn !== v) root.bar.toggleWifi(); } }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Nearby Networks"); visible: root.bar && root.bar.wifiOn }
                SCard {
                    t: pal
                    visible: root.bar && root.bar.wifiOn
                    Repeater {
                        model: root.bar ? root.bar.wifiNets : []
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            title: modelData.ssid + (modelData.inUse ? "  ✓" : "")
                            subtitle: (modelData.secure ? I18n.tr("Secured") : I18n.tr("Open")) + (saved ? I18n.tr(" · Saved") : "") + " · " + modelData.signal + "%"
                            SButton {
                                t: pal
                                text: modelData.inUse ? I18n.tr("Connected") : (saved || !modelData.secure ? I18n.tr("Connect") : I18n.tr("Join…"))
                                enabled: !(root.bar && root.bar.wifiBusy !== "")
                                onClicked: {
                                    if (modelData.inUse) return;
                                    if (saved || !modelData.secure) root.bar.connectWifi(modelData.ssid, "");
                                    else { prefsWindow.visible = false; root.bar.wifiJoin ? root.bar.wifiJoin(modelData.ssid) : null; }
                                }
                            }
                        }
                    }
                }
                Row {
                    spacing: 8
                    SButton { t: pal; text: I18n.tr("Scan Again"); onClicked: if (root.bar) root.bar.scanWifi() }
                }
                SLabel { t: pal; color: "#FF6961"; text: root.bar ? root.bar.wifiError : ""; visible: root.bar && root.bar.wifiError !== "" }
                SLabel { t: pal; header: true; text: I18n.tr("Known Networks"); visible: wifiPane.savedNets.length > 0 }
                SCard {
                    t: pal
                    visible: wifiPane.savedNets.length > 0
                    Repeater {
                        model: wifiPane.savedNets
                        delegate: SRow {
                            required property var modelData
                            readonly property bool saved: modelData.saved || wifiPane.isSavedSsid(modelData.ssid)
                            readonly property var liveNet: wifiPane.liveNetFor(modelData)
                            readonly property bool forgetting: root.bar && root.bar.wifiForgetBusy === modelData.uuid
                            readonly property bool confirming: !forgetting && wifiPane.confirmForgetUuid === modelData.uuid
                            t: pal
                            title: modelData.name + (modelData.active ? "  ✓" : "")
                            subtitle: forgetting ? I18n.tr("Forgetting\u2026")
                                      : (confirming ? I18n.tr("Remove saved network and password?")
                                         : ((modelData.ssid && modelData.ssid !== modelData.name ? modelData.ssid + " · " : "")
                                            + (modelData.active ? I18n.tr("Connected")
                                               : (liveNet ? I18n.tr("In range · ") + liveNet.signal + "%" : I18n.tr("Out of range")))))
                            Row {
                                spacing: 6
                                SButton {
                                    t: pal
                                    visible: !confirming && modelData.active
                                    text: I18n.tr("Disconnect")
                                    onClicked: if (root.bar) root.bar.disconnectWifi()
                                }
                                SButton {
                                    t: pal
                                    visible: !confirming && !modelData.active && liveNet !== null
                                    text: I18n.tr("Connect")
                                    enabled: !(root.bar && root.bar.wifiBusy !== "")
                                    onClicked: if (root.bar) root.bar.connectSavedWifi(modelData.uuid, modelData.ssid || modelData.name)
                                }
                                SButton {
                                    t: pal
                                    visible: !confirming
                                    text: I18n.tr("Forget")
                                    enabled: !(root.bar && root.bar.wifiForgetBusy !== "")
                                    onClicked: { wifiPane.confirmForgetUuid = modelData.uuid; wifiConfirmReset.restart(); }
                                }
                                SButton {
                                    t: pal
                                    visible: confirming
                                    text: I18n.tr("Cancel")
                                    onClicked: { wifiPane.confirmForgetUuid = ""; wifiConfirmReset.stop(); }
                                }
                                SButton {
                                    t: pal
                                    visible: confirming
                                    filledDestructive: true
                                    text: I18n.tr("Confirm")
                                    enabled: !(root.bar && root.bar.wifiForgetBusy !== "")
                                    onClicked: {
                                        wifiPane.confirmForgetUuid = "";
                                        wifiConfirmReset.stop();
                                        if (root.bar) root.bar.forgetWifi(modelData.uuid);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // ── Bluetooth ── (uses the Menu Bar's Bluetooth backend, so pairing, scanning and errors behave like the Control Center)
        Component {
            id: paneBt
            Column {
                id: btPane
                spacing: 10
                property string confirmForgetMac: ""
                Timer { id: btConfirmReset; interval: 4000; onTriggered: btPane.confirmForgetMac = "" }
                readonly property var bar: root.bar
                readonly property var allDevs: bar ? bar.btDevices : []
                readonly property var myDevs: allDevs.filter(function (d) { return d.paired || d.connected; })
                readonly property var nearby: allDevs.filter(function (d) { return !d.paired && !d.connected; })
                Component.onCompleted: { if (bar) { bar.refreshBt(); bar.scanBt(); } }
                Timer { interval: 4000; repeat: true; running: prefsWindow.visible; onTriggered: if (btPane.bar) btPane.bar.refreshBt() }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Bluetooth")
                        subtitle: root.bar && root.bar.btOn ? I18n.tr("This computer is discoverable as \"") + root.userName + "\"" : I18n.tr("Off")
                        SSwitch { t: pal; checked: root.bar ? root.bar.btOn : false; onToggled: v => { if (root.bar && root.bar.btOn !== v) root.bar.toggleBt(); } }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("My Devices"); visible: btPane.myDevs.length > 0 }
                SCard {
                    t: pal
                    visible: btPane.myDevs.length > 0
                    Repeater {
                        model: btPane.myDevs
                        delegate: SRow {
                            required property var modelData
                            readonly property bool busyThis: root.bar && root.bar.btBusy === modelData.mac
                            readonly property bool confirming: !busyThis && btPane.confirmForgetMac === modelData.mac
                            t: pal
                            title: modelData.name
                            subtitle: busyThis
                                      ? (root.bar.btBusyAction === "forget" ? I18n.tr("Forgetting\u2026")
                                         : (modelData.connected ? I18n.tr("Disconnecting\u2026") : I18n.tr("Connecting\u2026")))
                                      : (confirming ? I18n.tr("Unpair and remove this device?")
                                         : ((modelData.connected ? I18n.tr("Connected") : I18n.tr("Not Connected")) + (modelData.bat !== "" ? " \u00B7 " + modelData.bat + "%" : "")))
                            Row {
                                spacing: 6
                                SButton {
                                    t: pal; visible: !confirming; text: modelData.connected ? I18n.tr("Disconnect") : I18n.tr("Connect")
                                    enabled: !(root.bar && root.bar.btBusy !== "")
                                    onClicked: { if (root.bar) root.bar.connectBt(modelData.mac, modelData.connected); }
                                }
                                SButton {
                                    t: pal; visible: !confirming; text: I18n.tr("Forget")
                                    enabled: !(root.bar && root.bar.btBusy !== "")
                                    onClicked: { btPane.confirmForgetMac = modelData.mac; btConfirmReset.restart(); }
                                }
                                SButton {
                                    t: pal; visible: confirming; text: I18n.tr("Cancel")
                                    onClicked: { btPane.confirmForgetMac = ""; btConfirmReset.stop(); }
                                }
                                SButton {
                                    t: pal; visible: confirming; filledDestructive: true; text: I18n.tr("Confirm")
                                    enabled: !(root.bar && root.bar.btBusy !== "")
                                    onClicked: {
                                        btPane.confirmForgetMac = "";
                                        btConfirmReset.stop();
                                        if (root.bar) root.bar.forgetBt(modelData.mac);
                                    }
                                }
                            }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: (root.bar && root.bar.btScanning) ? I18n.tr("Nearby Devices \u2014 searching\u2026") : I18n.tr("Nearby Devices"); visible: root.bar && root.bar.btOn }
                SCard {
                    t: pal
                    visible: root.bar && root.bar.btOn
                    Repeater {
                        model: btPane.nearby
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            title: modelData.name
                            subtitle: root.bar && root.bar.btBusy === modelData.mac ? I18n.tr("Pairing\u2026") : I18n.tr("Not paired")
                            SButton {
                                t: pal; text: I18n.tr("Connect")
                                enabled: !(root.bar && root.bar.btBusy !== "")
                                onClicked: { if (root.bar) root.bar.connectBt(modelData.mac, false); }
                            }
                        }
                    }
                    SRow {
                        t: pal
                        visible: btPane.nearby.length === 0
                        title: root.bar && root.bar.btScanning ? I18n.tr("Searching for devices\u2026") : I18n.tr("No new devices found")
                        subtitle: I18n.tr("Put the device in pairing mode, then scan again")
                        SButton { t: pal; text: I18n.tr("Scan Again"); enabled: !(root.bar && root.bar.btScanning); onClicked: { if (root.bar) root.bar.scanBt(); } }
                    }
                }
                SLabel { t: pal; text: root.bar ? root.bar.btError : ""; visible: root.bar && root.bar.btError !== "" }
            }
        }

        // ── Network ──
        Component {
            id: paneNetwork
            Column {
                id: netPane
                spacing: 10
                property var devs: []
                Component.onCompleted: netProc.running = true
                Timer { interval: 4000; repeat: true; running: prefsWindow.visible; onTriggered: if (!netProc.running) netProc.running = true }
                Process {
                    id: netProc
                    command: ["sh", "-c", "nmcli -t -f DEVICE,TYPE,STATE,CONNECTION dev 2>/dev/null | grep -vE ':(loopback|wifi-p2p|bridge):' | while IFS=: read -r d t s c; do ip=$(ip -4 -o addr show \"$d\" 2>/dev/null | awk '{print $4}' | head -1); printf '%s\\t%s\\t%s\\t%s\\t%s\\n' \"$d\" \"$t\" \"$s\" \"$c\" \"$ip\"; done"]
                    stdout: StdioCollector {
                        onStreamFinished: {
                            var out = [], l = text.split("\n");
                            for (var i = 0; i < l.length; i++) { var f = l[i].split("\t"); if (f.length >= 3 && f[0] !== "") out.push({ dev: f[0], type: f[1], state: f[2], con: f[3] || "", ip: f[4] || "" }); }
                            netPane.devs = out;
                        }
                    }
                }
                SCard {
                    t: pal
                    Repeater {
                        model: netPane.devs
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            readonly property bool up: modelData.state.indexOf("connected") === 0
                            title: ({ ethernet: I18n.tr("Ethernet"), wifi: I18n.tr("Wi-Fi"), tun: modelData.dev === "tailscale0" ? I18n.tr("Tailscale") : I18n.tr("VPN") })[modelData.type] || modelData.dev
                            subtitle: (up ? I18n.tr("Connected") : I18n.tr("Not Connected")) + (modelData.con !== "" ? " · " + modelData.con : "") + (modelData.ip !== "" ? " · " + modelData.ip : "")
                            Rectangle { width: 10; height: 10; radius: 5; color: parent.up ? "#30D158" : pal.text3 }
                        }
                    }
                }
            }
        }

        // ── Battery ──
        Component {
            id: paneBattery
            Column {
                id: batPane
                spacing: 10
                readonly property var dev: UPower.displayDevice
                readonly property real pct: dev ? Math.round(dev.percentage <= 1 ? dev.percentage * 100 : dev.percentage) : 0
                readonly property bool charging: dev && (dev.state === UPowerDeviceState.Charging || dev.state === UPowerDeviceState.FullyCharged)
                property string profile: ""
                Component.onCompleted: ppGet.running = true
                Process { id: ppGet; command: ["powerprofilesctl", "get"]; stdout: StdioCollector { onStreamFinished: batPane.profile = text.trim() } }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Battery Level")
                        subtitle: batPane.charging ? I18n.tr("Charging") : (batPane.dev && batPane.dev.timeToEmpty > 0 ? Math.floor(batPane.dev.timeToEmpty / 3600) + " h " + Math.round(batPane.dev.timeToEmpty % 3600 / 60) + I18n.tr(" min remaining") : I18n.tr("On battery"))
                        Row {
                            spacing: 8
                            Rectangle {
                                width: 120; height: 10; radius: 5; color: pal.track; anchors.verticalCenter: parent.verticalCenter
                                Rectangle { width: parent.width * batPane.pct / 100; height: parent.height; radius: 5; color: batPane.pct <= 20 && !batPane.charging ? "#FF453A" : "#30D158" }
                            }
                            Text { text: batPane.pct + "%"; color: pal.text; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13; anchors.verticalCenter: parent.verticalCenter }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Energy Mode")
                        subtitle: I18n.tr("Power profile used by the system")
                        SSegmented {
                            t: pal; model: ["Low Power", "Automatic", "High Power"]; segWidth: 84
                            current: ["power-saver", "balanced", "performance"].indexOf(batPane.profile)
                            onPicked: i => { var p = ["power-saver", "balanced", "performance"][i]; Quickshell.execDetached(["powerprofilesctl", "set", p]); batPane.profile = p; }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Game Mode") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Game Mode")
                        subtitle: I18n.tr("Turns off blur, shadows, animations and Liquid Glass, pauses an animated wallpaper and uses the performance power profile. Everything comes back when it turns off.")
                        SSwitch { t: pal; checked: root.bar ? root.bar.gamingMode : false; onToggled: v => { if (root.bar) root.bar.gamingMode = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Turn on automatically for fullscreen games")
                        subtitle: root.bar && root.bar.gamingAutoActive ? I18n.tr("On now: a game is fullscreen") : I18n.tr("Steam, Sober (Roblox), Minecraft, Lutris, Heroic and Windows games")
                        SSwitch { t: pal; checked: root.bar ? root.bar.gamingAuto : true; onToggled: v => { if (root.bar) root.bar.gamingAuto = v; } }
                    }
                }
            }
        }

        // ── Control Center ──
        Component {
            id: paneCC
            Column {
                spacing: 10
                SLabel { t: pal; text: I18n.tr("Choose which controls appear in Control Center. You can also drag them around in Control Center → Edit Controls.") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Frosted background")
                        subtitle: I18n.tr("Add a blurred, translucent panel behind Control Center. The panel shadow is disabled while this is on.")
                        SSwitch { t: pal; checked: root.bar ? root.bar.ccBackground : false; onToggled: v => { if (root.bar) root.bar.ccBackground = v; } }
                    }
                }
                SCard {
                    t: pal
                    Repeater {
                        model: root.bar ? root.bar.ccCatalog : []
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            title: I18n.tr(modelData.label)
                            SSwitch {
                                t: pal
                                checked: root.bar ? root.bar.ccControls.indexOf(modelData.id) >= 0 : false
                                onToggled: v => {
                                    if (!root.bar) return;
                                    var cl = root.bar.ccControls.filter(function (x) { return x !== modelData.id; });
                                    if (v) cl.push(modelData.id);
                                    root.bar.ccControls = cl;
                                }
                            }
                        }
                    }
                }
            }
        }

        // ── Desktop & Dock = Dock + Dock Behavior ──
        Component {
            id: paneDesktopDock
            Column {
                spacing: 18
                Loader { width: parent.width; sourceComponent: paneDock }
                SLabel { t: pal; header: true; text: I18n.tr("Desktop") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Desktop Icons")
                        subtitle: I18n.tr("Show files, folders, images and .desktop app shortcuts. Icons automatically avoid desktop widgets.")
                        SSwitch { t: pal; checked: root.desktopIcons; onToggled: v => root.desktopIcons = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Show Trash on Desktop")
                        subtitle: I18n.tr("Add a Trash icon alongside your desktop files.")
                        SSwitch { t: pal; checked: root.desktopTrash; onToggled: v => root.desktopTrash = v }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Icon Size")
                        subtitle: I18n.tr("Desktop icon size (") + root.desktopIconSize + " px)"
                        SSlider {
                            t: pal; from: 32; to: 128; stepSize: 2
                            value: root.desktopIconSize
                            leftLabel: I18n.tr("Small"); rightLabel: I18n.tr("Large")
                            resetValue: 48
                            onMoved: v => root.desktopIconSize = Math.round(v / 2) * 2
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Double-click") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Empty desktop")
                        subtitle: I18n.tr("Double-clicking an icon still opens it.")
                        SPopUp {
                            t: pal
                            model: [I18n.tr("Lock Screen"), I18n.tr("Edit Widgets"), I18n.tr("Toggle Widgets"),
                                    I18n.tr("Show Desktop"), I18n.tr("Open Launcher"), I18n.tr("Create Folder"),
                                    I18n.tr("Choose Each Time"), I18n.tr("Custom Command"), I18n.tr("Off")]
                            current: Math.max(0, ["lock", "edit", "toggle-widgets", "show-desktop", "launcher", "new-folder", "choose", "custom", "off"].indexOf(root.desktopDoubleClickAction))
                            onPicked: i => root.desktopDoubleClickAction = ["lock", "edit", "toggle-widgets", "show-desktop", "launcher", "new-folder", "choose", "custom", "off"][i]
                        }
                    }
                    SRow {
                        visible: root.desktopDoubleClickAction === "custom"
                        t: pal
                        title: I18n.tr("Command")
                        subtitle: I18n.tr("Runs as your user when you double-click the empty desktop.")
                        TextField {
                            width: 250; height: 36
                            text: root.desktopDoubleClickCommand
                            placeholderText: I18n.tr("For example: kitty")
                            placeholderTextColor: pal.text2
                            color: pal.text
                            font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                            leftPadding: 10; rightPadding: 10
                            selectByMouse: true
                            onTextEdited: root.desktopDoubleClickCommand = text
                            background: Rectangle {
                                radius: 7
                                color: pal.dark ? "#303033" : "#FFFFFF"
                                border.width: 1
                                border.color: parent.activeFocus ? pal.accent : pal.cardBorder
                            }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Stage Manager") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Show Stage Manager")
                        subtitle: I18n.tr("Show a 3D perspective stack of recent background windows on the left edge of your screen.")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.stageManager : true
                            onToggled: v => { if (root.bar) root.bar.stageManager = v; }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("App Switcher (Alt + Tab)") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Style")
                        subtitle: I18n.tr("Liquid Glass refracts what's behind it, Frosted blurs it, Opaque is a solid panel")
                        SSegmented {
                            t: pal
                            model: ["Liquid Glass", "Frosted", "Opaque"]
                            segWidth: 92
                            current: Math.max(0, ["glass", "frosted", "opaque"].indexOf(root.bar ? root.bar.switcherStyle : "glass"))
                            onPicked: i => { if (root.bar) root.bar.switcherStyle = ["glass", "frosted", "opaque"][i]; }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Behavior") }
                Loader { width: parent.width; sourceComponent: paneBehavior }
            }
        }

        // ── Widgets ──
        Component {
            id: paneWidgets
            Column {
                id: wgPane
                spacing: 10
                readonly property var wdg: root.hub ? root.hub.widgets : null
                readonly property int total: (wdg && wdg.rev >= 0) ? wdg.widgetCount : 0
                readonly property bool editing: wdg ? wdg.editing : false
                function removeAll() {
                    if (!wdg) return;
                    var ids = [];
                    for (var i = 0; i < wdg.model.count; i++) ids.push(wdg.model.get(i).wid);
                    for (var k = 0; k < ids.length; k++) wdg.removeWidget(ids[k]);
                }
                function removeOne(type) {
                    if (!wdg) return;
                    for (var i = wdg.model.count - 1; i >= 0; i--)
                        if (wdg.model.get(i).wtype === type) { wdg.removeWidget(wdg.model.get(i).wid); return; }
                }

                // ── Layout ──
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Arrange widgets")
                        subtitle: wgPane.editing
                                  ? I18n.tr("Editing is on: drag widgets to move them, pull the bottom-right handle to resize, use the minus badge to remove them, then click Stop Editing.")
                                  : I18n.tr("Click Edit on Desktop to move or resize widgets and remove them with the minus badge.")
                        SButton {
                            t: pal
                            text: wgPane.editing ? I18n.tr("Stop Editing") : I18n.tr("Edit on Desktop")
                            onClicked: { if (wgPane.wdg) wgPane.wdg.editing = !wgPane.wdg.editing; }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Widget size")
                        subtitle: I18n.tr("Makes every desktop widget smaller or larger (") + Math.round((wgPane.wdg ? wgPane.wdg.widgetScale : 1) * 100) + "%)"
                        SSlider {
                            t: pal
                            from: 0.6; to: 1.5; stepSize: 0.05
                            value: wgPane.wdg ? wgPane.wdg.widgetScale : 1
                            leftLabel: I18n.tr("Small"); rightLabel: I18n.tr("Large")
                            resetValue: 1.0
                            onMoved: v => { if (wgPane.wdg) wgPane.wdg.widgetScale = Math.round(v * 100) / 100; }
                        }
                    }
                }

                // ── Add ──
                // One tidy block per widget: name + hint on top, then   Style · Size · Add   on one line that wraps on a narrow window.
                SLabel { t: pal; header: true; text: I18n.tr("Add a Widget") }
                SCard {
                    t: pal
                    Repeater {
                        model: [
                            { type: "weather",  name: I18n.tr("Weather"),  hint: I18n.tr("Current conditions, hourly and daily forecast"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "screentime", name: I18n.tr("Screen Time"), hint: I18n.tr("Today's usage, hourly activity and most-used apps"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "calendar", name: I18n.tr("Calendar"), hint: I18n.tr("Today's date and the month"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "clock",    name: I18n.tr("Clock"),    hint: I18n.tr("Analog clock face"), styles: [["liquid", I18n.tr("Liquid Glass")], ["light", I18n.tr("Light")], ["dark", I18n.tr("Dark")]] },
                            { type: "player",   name: I18n.tr("Player"),   hint: I18n.tr("Now Playing with controls and lyrics"), styles: [["liquid", I18n.tr("Liquid Glass")], ["light", I18n.tr("Light")], ["dark", I18n.tr("Dark")]] },
                            { type: "image",    name: I18n.tr("Image"),    hint: I18n.tr("Your own picture (you choose the file)"), styles: [["normal", I18n.tr("Photo")]] },
                            { type: "sysmon",   name: I18n.tr("System Monitor"), hint: I18n.tr("Live CPU, RAM, Disk, Thermal and Network"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "battery",  name: I18n.tr("Battery"), hint: I18n.tr("Laptop and connected device battery levels"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]], sizes: ["small", "medium"] },
                            { type: "stocks",   name: I18n.tr("Stocks & Crypto"), hint: I18n.tr("Live market prices, changes and sparklines"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "reminders", name: I18n.tr("Reminders"), hint: I18n.tr("Shared interactive checklist and completed items"), styles: [["liquid", I18n.tr("Liquid Glass")], ["normal", I18n.tr("Normal")]] },
                            { type: "gif",      name: I18n.tr("GIF"),      hint: I18n.tr("Animated GIF or WebP loop"), styles: [["normal", I18n.tr("Loop")]] }
                        ]
                        delegate: Item {
                            id: addRow
                            required property var modelData
                            required property int index
                            property int styleIdx: 0
                            property int sizeIdx: modelData.sizes ? 0 : 1
                            readonly property var sizeKeys: modelData.sizes || ["small", "medium", "large"]
                            readonly property int onDesktop: (wgPane.wdg && wgPane.wdg.rev >= 0) ? wgPane.wdg.count(modelData.type) : 0
                            width: parent ? parent.width : 0
                            height: 12 + head.height + 10 + ctl.height + 14

                            Rectangle { visible: addRow.index > 0; x: 14; width: parent.width - 14; height: 1; color: pal.sep }

                            // name, hint and how many are already on the desktop
                            Item {
                                id: head
                                x: 14; y: 12
                                width: parent.width - 28
                                height: Math.max(nameCol.height, badge.height)
                                Column {
                                    id: nameCol
                                    width: parent.width - badge.width - 12
                                    spacing: 2
                                    Text { width: parent.width; text: addRow.modelData.name; elide: Text.ElideRight; color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 13; font.weight: Font.DemiBold }
                                    Text { width: parent.width; text: addRow.modelData.hint; wrapMode: Text.WordWrap; color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12 }
                                }
                                Row {
                                    id: badge
                                    anchors.right: parent.right
                                    anchors.top: parent.top
                                    spacing: 8
                                    visible: addRow.onDesktop > 0
                                    Text {
                                        anchors.verticalCenter: parent.verticalCenter
                                        text: addRow.onDesktop + I18n.tr(" on desktop")
                                        color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12
                                    }
                                    SButton { t: pal; text: "\u2212"; onClicked: wgPane.removeOne(addRow.modelData.type) }
                                }
                            }

                            // style · size · add
                            Flow {
                                id: ctl
                                x: 14; y: 12 + head.height + 10
                                width: parent.width - 28
                                spacing: 10
                                SSegmented {
                                    t: pal
                                    visible: addRow.modelData.styles.length > 1
                                    model: addRow.modelData.styles.map(function (s) { return s[1]; })
                                    segWidth: 88
                                    current: addRow.styleIdx
                                    onPicked: i => addRow.styleIdx = i
                                }
                                SSegmented {
                                    t: pal
                                    model: addRow.sizeKeys.map(function (s) { return wgPane.wdg ? wgPane.wdg.sizeNames[s] : s; })
                                    segWidth: 64
                                    current: addRow.sizeIdx
                                    onPicked: i => addRow.sizeIdx = i
                                }
                                SButton {
                                    t: pal
                                    text: "+ " + I18n.tr("Add")
                                    onClicked: {
                                        if (!wgPane.wdg) return;
                                        var sz = addRow.sizeKeys[addRow.sizeIdx];
                                        if (addRow.modelData.type === "image") wgPane.wdg.pickImage("", sz);
                                        else if (addRow.modelData.type === "gif") wgPane.wdg.pickGif("", sz);
                                        else wgPane.wdg.addWidget(addRow.modelData.type, addRow.modelData.styles[addRow.styleIdx][0], sz);
                                    }
                                }
                            }
                        }
                    }
                }
                SLabel {
                    t: pal
                    visible: wgPane.wdg && wgPane.wdg.pickError !== ""
                    text: wgPane.wdg ? wgPane.wdg.pickError : ""
                    color: pal.danger
                }
                SLabel {
                    t: pal
                    text: I18n.tr("Image widgets open a file picker (needs zenity, kdialog or yad). To change a picture later, use Edit on Desktop and press Choose Image on the widget.")
                }

                // ── On the desktop now ──
                SLabel { t: pal; header: true; text: I18n.tr("On Your Desktop") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        visible: wgPane.total === 0
                        title: I18n.tr("No widgets yet")
                        subtitle: I18n.tr("Add one above and it appears on the desktop.")
                    }
                    Repeater {
                        model: wgPane.wdg ? wgPane.wdg.model : null
                        delegate: SRow {
                            id: placedRow
                            required property string wid
                            required property string wtype
                            required property string wstyle
                            required property string wsize
                            t: pal
                            title: (wgPane.wdg ? (wgPane.wdg.typeNames[wtype] || wtype) : wtype)
                            subtitle: (wgPane.wdg ? (wgPane.wdg.sizeNames[wsize] || wsize) : wsize) + "  \u00B7  " + (wgPane.wdg ? (wgPane.wdg.styleNames[wstyle] || wstyle) : wstyle)
                            SButton { t: pal; text: I18n.tr("Remove"); onClicked: { if (wgPane.wdg) wgPane.wdg.removeWidget(placedRow.wid); } }
                        }
                    }
                    SRow {
                        t: pal
                        visible: wgPane.total > 1
                        title: I18n.tr("Remove all widgets")
                        SButton { t: pal; text: I18n.tr("Remove All"); onClicked: wgPane.removeAll() }
                    }
                }

                // ── Weather ──
                SLabel { t: pal; header: true; text: I18n.tr("Weather") }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Temperature unit")
                        subtitle: I18n.tr("Used by the Weather widget")
                        SSegmented {
                            t: pal
                            model: ["\u00B0C", "\u00B0F"]
                            segWidth: 56
                            current: wgPane.wdg && wgPane.wdg.tempUnit === "F" ? 1 : 0
                            onPicked: i => { if (wgPane.wdg) wgPane.wdg.tempUnit = (i === 1 ? "F" : "C"); }
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Location")
                        subtitle: I18n.tr("Automatic uses your IP address; or type a city name")
                        SSegmented {
                            t: pal
                            model: ["Automatic", "City"]
                            segWidth: 80
                            current: wgPane.wdg && wgPane.wdg.locMode === "city" ? 1 : 0
                            onPicked: i => { if (wgPane.wdg) wgPane.wdg.locMode = (i === 1 ? "city" : "auto"); }
                        }
                    }
                    SRow {
                        t: pal
                        visible: wgPane.wdg && wgPane.wdg.locMode === "city"
                        title: I18n.tr("City")
                        subtitle: I18n.tr("For example: Riyadh, Dubai, London")
                        Rectangle {
                            width: 210; height: 26; radius: 6
                            color: pal.ctrl
                            border.width: 1
                            border.color: pal.cardBorder
                            TextInput {
                                anchors.fill: parent
                                anchors.leftMargin: 8; anchors.rightMargin: 8
                                verticalAlignment: TextInput.AlignVCenter
                                clip: true
                                selectByMouse: true
                                color: pal.text
                                selectionColor: pal.textHighlight
                                font.family: root.fontForWeight(Font.Normal, pal.fam)
                                font.pixelSize: 12
                                text: wgPane.wdg ? wgPane.wdg.cityName : ""
                                onEditingFinished: { if (wgPane.wdg) wgPane.wdg.cityName = text; }
                            }
                        }
                    }
                }
            }
        }

        // ── Displays ──
        Component {
            id: paneDisplays
            Column {
                id: dispPane
                spacing: 10
                property var mons: []
                Component.onCompleted: { monList.running = true; root.refreshMons(); }
                Process {
                    id: monList
                    command: ["hyprctl", "-j", "monitors"]
                    stdout: StdioCollector { onStreamFinished: { try { dispPane.mons = JSON.parse(text); } catch (e) {} } }
                }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Brightness")
                        SSlider { t: pal; resetValue: 0.5; value: root.bar ? root.bar.brightness : 0.5; onMoved: v => { if (root.bar) root.bar.setBrightness(v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Night Shift")
                        subtitle: I18n.tr("Warmer colours to reduce blue light")
                        SSwitch { t: pal; checked: root.bar ? root.bar.nightOn : false; onToggled: v => { if (root.bar) root.bar.nightOn = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Colour Temperature"); visible: root.bar && root.bar.nightOn
                        SSlider {
                            t: pal; resetValue: 0.571; leftLabel: I18n.tr("Less Warm"); rightLabel: I18n.tr("More Warm")
                            value: root.bar ? 1 - (root.bar.nightTemp - 2500) / 3500 : 0.5
                            onMoved: v => { if (root.bar) root.bar.nightTemp = Math.round(2500 + (1 - v) * 3500); }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Displays") }
                // keep / revert sheet (macOS: "Keep these display settings?")
                Rectangle {
                    visible: root.pendingOut !== ""
                    width: parent.width; height: 64; radius: 10
                    color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.22)
                    border.width: 1; border.color: Qt.rgba(root.accent.r, root.accent.g, root.accent.b, 0.6)
                    Text {
                        x: 14; anchors.verticalCenter: parent.verticalCenter
                        width: parent.width - 220; wrapMode: Text.WordWrap
                        text: I18n.tr("Keep these display settings? Reverting in ") + root.revertLeft + " s."
                        color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 13; font.weight: Font.DemiBold
                    }
                    Row {
                        anchors.right: parent.right; anchors.rightMargin: 12; anchors.verticalCenter: parent.verticalCenter
                        spacing: 8
                        SButton { t: pal; text: I18n.tr("Revert"); onClicked: root.revertMode() }
                        SButton { t: pal; text: I18n.tr("Keep Changes"); onClicked: root.keepMode() }
                    }
                }
                SCard {
                    t: pal
                    visible: root.monList.length > 1
                    SRow {
                        t: pal; title: I18n.tr("Main display")
                        subtitle: I18n.tr("The Dock, the lock screen controls and new widgets go here")
                        SSegmented {
                            t: pal
                            model: root.monList.map(function (m) { return m.name; })
                            segWidth: 96
                            current: { var p = root.monitorPrimary || root.monitor; for (var i = 0; i < root.monList.length; i++) if (root.monList[i].name === p) return i; return -1; }
                            onPicked: i => root.setPrimary(root.monList[i].name)
                        }
                    }
                }
                Repeater {
                    model: root.monList
                    delegate: SCard {
                        id: monCard
                        required property var modelData
                        t: pal
                        // available modes → resolutions (largest first) and the refresh rates of the chosen one
                        readonly property var modes: {
                            var seen = {}, out = [];
                            var am = modelData.availableModes || [];
                            for (var i = 0; i < am.length; i++) {
                                var m = /^(\d+)x(\d+)@([\d.]+)Hz$/.exec(am[i]); if (!m) continue;
                                var k = m[1] + "x" + m[2] + "@" + parseFloat(m[3]).toFixed(2);
                                if (seen[k]) continue; seen[k] = true;
                                out.push({ w: parseInt(m[1]), h: parseInt(m[2]), hz: parseFloat(m[3]) });
                            }
                            return out;
                        }
                        readonly property var resolutions: {
                            var seen = {}, out = [];
                            for (var i = 0; i < modes.length; i++) { var r = modes[i].w + "x" + modes[i].h; if (!seen[r]) { seen[r] = true; out.push(modes[i]); } }
                            out.sort(function (a, b) { return b.w * b.h - a.w * a.h; });
                            var cur = modelData.width + "x" + modelData.height;
                            if (!seen[cur]) out.unshift({ w: modelData.width, h: modelData.height, hz: modelData.refreshRate, custom: true });
                            return out;
                        }
                        property string selRes: modelData.width + "x" + modelData.height
                        readonly property var rates: {
                            var out = [];
                            for (var i = 0; i < modes.length; i++) if (modes[i].w + "x" + modes[i].h === selRes && out.indexOf(Math.round(modes[i].hz)) < 0) out.push(Math.round(modes[i].hz));
                            out.sort(function (a, b) { return b - a; });
                            if (out.length === 0) out.push(Math.round(modelData.refreshRate));
                            return out;
                        }
                        function bestHz(res, hz) {
                            var best = null;
                            for (var i = 0; i < modes.length; i++) if (modes[i].w + "x" + modes[i].h === res && (best === null || Math.abs(modes[i].hz - hz) < Math.abs(best - hz))) best = modes[i].hz;
                            return best === null ? hz : best;
                        }
                        SRow {
                            t: pal
                            title: (modelData.description || modelData.name).replace(/\s*\(.*\)$/, "")
                            subtitle: modelData.name + " · " + modelData.width + " × " + modelData.height + " @ " + Math.round(modelData.refreshRate) + I18n.tr(" Hz · Scale ") + modelData.scale
                        }
                        SRow {
                            t: pal; title: I18n.tr("Resolution")
                            SPopUp {
                                t: pal
                                model: monCard.resolutions.map(function (r) { return r.w + " × " + r.h + (r.custom ? "  (current)" : ""); })
                                current: { for (var i = 0; i < monCard.resolutions.length; i++) if (monCard.resolutions[i].w + "x" + monCard.resolutions[i].h === monCard.selRes) return i; return 0; }
                                onPicked: i => {
                                    var r = monCard.resolutions[i];
                                    if (r.custom) return;
                                    monCard.selRes = r.w + "x" + r.h;
                                    var hz = monCard.bestHz(monCard.selRes, monCard.modelData.refreshRate);
                                    root.tryMode(monCard.modelData.name, monCard.selRes + "@" + hz.toFixed(2));
                                }
                            }
                        }
                        SRow {
                            t: pal; title: I18n.tr("Refresh rate")
                            SPopUp {
                                t: pal
                                model: monCard.rates.map(function (h) { return h + " Hz"; })
                                current: { var c = Math.round(monCard.modelData.refreshRate), i = monCard.rates.indexOf(c); return i < 0 ? 0 : i; }
                                onPicked: i => {
                                    var hz = monCard.bestHz(monCard.selRes, monCard.rates[i]);
                                    root.tryMode(monCard.modelData.name, monCard.selRes + "@" + hz.toFixed(2));
                                }
                            }
                        }
                    }
                }
            }
        }

        // ── Notifications ──
        Component {
            id: paneNotif
            Column {
                spacing: 10
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Show notification banners")
                        subtitle: I18n.tr("Off = Do Not Disturb: notifications still go to Notification Center, without banners")
                        SSwitch { t: pal; checked: root.bar ? !root.bar.notifDnd : true; onToggled: v => { if (root.bar) root.bar.notifDnd = !v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Play sound for notifications")
                        SSwitch { t: pal; checked: root.bar ? root.bar.uiSounds : true; onToggled: v => { if (root.bar) root.bar.uiSounds = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Screenshot notifications")
                        SSwitch { t: pal; checked: root.bar ? root.bar.screenshotNotify : true; onToggled: v => { if (root.bar) root.bar.screenshotNotify = v; } }
                    }
                }
                Row {
                    spacing: 8
                    SButton { t: pal; text: I18n.tr("Send Test Notification"); onClicked: Quickshell.execDetached(["notify-send", "-a", I18n.tr("Settings"), I18n.tr("Test notification"), I18n.tr("Notifications are working")]) }
                    SButton { t: pal; text: I18n.tr("Clear Notification Center"); onClicked: if (root.bar) root.bar.notifClearAnimated() }
                }
            }
        }

        // ── Sound ──
        Component {
            id: paneSound
            Column {
                id: sndPane
                spacing: 10
                readonly property var outs: Pipewire.nodes.values.filter(function (n) { return n.isSink && !n.isStream && n.audio; })
                readonly property var ins: Pipewire.nodes.values.filter(function (n) { return !n.isSink && !n.isStream && n.audio && (n.name || "").indexOf("monitor") < 0; })
                readonly property var src: Pipewire.defaultAudioSource
                PwObjectTracker { objects: [Pipewire.defaultAudioSink, Pipewire.defaultAudioSource] }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Play user interface sound effects")
                        SSwitch { t: pal; checked: root.bar ? root.bar.uiSounds : true; onToggled: v => { if (root.bar) root.bar.uiSounds = v; } }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Output") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Output volume")
                        SSlider { t: pal; resetValue: 0.5; value: root.bar ? (root.bar.muted ? 0 : root.bar.volume) : 0; onMoved: v => { if (root.bar) root.bar.setVolume(v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Mute")
                        SSwitch { t: pal; checked: root.bar ? root.bar.muted : false; onToggled: v => { if (root.bar && root.bar.muted !== v) root.bar.toggleMute(); } }
                    }
                    Repeater {
                        model: sndPane.outs
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            title: modelData.description || modelData.nickname || modelData.name
                            id: devRowSink
                            readonly property bool cur: Pipewire.defaultAudioSink === modelData
                            subtitle: cur ? I18n.tr("Selected") : ""
                            SButton { t: pal; text: devRowSink.cur ? I18n.tr("In Use") : I18n.tr("Use"); onClicked: Pipewire.preferredDefaultAudioSink = devRowSink.modelData }
                        }
                    }
                }
                SLabel { t: pal; header: true; text: I18n.tr("Input") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Input volume")
                        SSlider { t: pal; resetValue: 1.0; value: sndPane.src && sndPane.src.audio ? sndPane.src.audio.volume : 0; onMoved: v => { if (sndPane.src && sndPane.src.audio) sndPane.src.audio.volume = v; } }
                    }
                    Repeater {
                        model: sndPane.ins
                        delegate: SRow {
                            required property var modelData
                            t: pal
                            title: modelData.description || modelData.nickname || modelData.name
                            id: devRowSource
                            readonly property bool cur: Pipewire.defaultAudioSource === modelData
                            subtitle: cur ? I18n.tr("Selected") : ""
                            SButton { t: pal; text: devRowSource.cur ? I18n.tr("In Use") : I18n.tr("Use"); onClicked: Pipewire.preferredDefaultAudioSource = devRowSource.modelData }
                        }
                    }
                }
            }
        }

        // ── Focus ──
        Component {
            id: paneFocus
            Column {
                spacing: 10
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Do Not Disturb")
                        subtitle: I18n.tr("Silences notification banners")
                        SSwitch { t: pal; checked: root.bar ? root.bar.notifDnd : false; onToggled: v => { if (root.bar) root.bar.notifDnd = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Keep Awake")
                        subtitle: I18n.tr("Stop the computer from going to sleep or locking")
                        SSwitch { t: pal; checked: root.bar ? root.bar.keepAwake : false; onToggled: v => { if (root.bar) root.bar.keepAwake = v; } }
                    }
                }
            }
        }

        // ── Screen Time ──
        Component {
            id: paneScreenTime
            Column {
                id: screenTimePane
                spacing: 10
                property string actionNotice: ""
                property string actionNoticeKey: ""
                property string editorMode: ""
                property int editorIndex: -1
                property string formName: ""
                property string formKeywords: ""
                property string formLimit: "60"
                property string formStart: "20:00"
                property string formEnd: "07:00"
                property string formDays: "Every day"
                property bool formEnabled: true
                property string formError: ""
                function showActionNotice(msg, key) {
                    screenTimePane.actionNotice = msg
                    screenTimePane.actionNoticeKey = key
                    screenTimeNoticeTimer.restart()
                }
                function editCategory(index) {
                    if (editorMode === "category" && editorIndex === index) { editorMode = ""; return }
                    var item = index >= 0 ? root.screenTimePreferences.categories[index] : null
                    screenTimePane.editorMode = "category"
                    screenTimePane.editorIndex = index
                    screenTimePane.formName = item ? item.name : ""
                    screenTimePane.formKeywords = item ? (item.keywords || "") : ""
                    screenTimePane.formLimit = item ? String(item.limitMinutes) : "60"
                    screenTimePane.formError = ""
                    screenTimePane.actionNotice = ""
                }
                function editSchedule(index) {
                    if (editorMode === "schedule" && editorIndex === index) { editorMode = ""; return }
                    var item = index >= 0 ? root.screenTimePreferences.schedules[index] : null
                    screenTimePane.editorMode = "schedule"
                    screenTimePane.editorIndex = index
                    screenTimePane.formName = item ? item.name : ""
                    screenTimePane.formStart = item ? item.start : "20:00"
                    screenTimePane.formEnd = item ? item.end : "07:00"
                    screenTimePane.formDays = item ? item.days : "Every day"
                    screenTimePane.formEnabled = item ? !!item.enabled : true
                    screenTimePane.formError = ""
                    screenTimePane.actionNotice = ""
                }
                function saveEditor() {
                    var ok = false
                    if (editorMode === "category")
                        ok = root.screenTimeSaveCategory(formName, formLimit, formKeywords, editorIndex)
                    else if (editorMode === "schedule")
                        ok = root.screenTimeSaveSchedule(formName, formStart, formEnd, formDays, formEnabled, editorIndex)
                    if (ok) {
                        editorMode = ""
                        formError = ""
                    } else {
                        formError = editorMode === "category" ? I18n.tr("Enter a unique name and a valid daily limit") : I18n.tr("Enter a name and times in HH:MM format")
                    }
                }
                Timer {
                    id: screenTimeNoticeTimer
                    interval: 3200
                    onTriggered: {
                        screenTimePane.actionNotice = ""
                        screenTimePane.actionNoticeKey = ""
                    }
                }

                Component {
                    id: categoryEditorComponent
                    Rectangle {
                        id: categoryPanel
                        property int recordIndex: -1
                        property bool expanded: false
                        width: parent ? parent.width : 0
                        implicitHeight: categoryForm.implicitHeight + 28
                        radius: 11
                        color: pal.dark ? "#242426" : "#F1F2F4"
                        border.width: 1
                        border.color: pal.cardBorder
                        Column {
                            id: categoryForm
                            x: 14; y: 14
                            width: parent.width - 28
                            spacing: 9
                            TextField {
                                id: categoryNameField
                                width: parent.width; height: 38
                                text: screenTimePane.formName
                                placeholderText: I18n.tr("Category name")
                                placeholderTextColor: pal.text2
                                color: pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                selectByMouse: true
                                opacity: 0
                                onTextChanged: screenTimePane.formName = text
                                background: Rectangle {
                                    radius: 7
                                    color: pal.dark ? "#303033" : "#FFFFFF"
                                    border.width: 1
                                    border.color: categoryNameField.activeFocus ? pal.accent : pal.cardBorder
                                }
                            }
                            TextField {
                                id: categoryLimitField
                                width: parent.width; height: 38
                                text: screenTimePane.formLimit
                                placeholderText: I18n.tr("Daily limit in minutes")
                                placeholderTextColor: pal.text2
                                validator: IntValidator { bottom: 1; top: 1440 }
                                color: pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                selectByMouse: true
                                opacity: 0
                                onTextChanged: screenTimePane.formLimit = text
                                background: Rectangle {
                                    radius: 7
                                    color: pal.dark ? "#303033" : "#FFFFFF"
                                    border.width: 1
                                    border.color: categoryLimitField.activeFocus ? pal.accent : pal.cardBorder
                                }
                            }
                            TextField {
                                id: categoryKeywordsField
                                width: parent.width; height: 38
                                text: screenTimePane.formKeywords
                                placeholderText: I18n.tr("App name matches, comma separated")
                                placeholderTextColor: pal.text2
                                color: pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                selectByMouse: true
                                opacity: 0
                                onTextChanged: screenTimePane.formKeywords = text
                                background: Rectangle {
                                    radius: 7
                                    color: pal.dark ? "#303033" : "#FFFFFF"
                                    border.width: 1
                                    border.color: categoryKeywordsField.activeFocus ? pal.accent : pal.cardBorder
                                }
                            }
                            Text {
                                visible: screenTimePane.formError !== "" && screenTimePane.editorMode === "category"
                                width: parent.width
                                text: screenTimePane.formError
                                wrapMode: Text.WordWrap
                                color: pal.danger
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11
                                opacity: visible ? 1 : 0
                                Behavior on opacity { NumberAnimation { duration: 130 } }
                            }
                            Row {
                                id: categoryActions
                                spacing: 8
                                opacity: 0
                                SButton { t: pal; text: I18n.tr("Save"); onClicked: screenTimePane.saveEditor() }
                                SButton { t: pal; text: I18n.tr("Cancel"); onClicked: screenTimePane.editorMode = "" }
                                SButton {
                                    visible: categoryPanel.recordIndex >= 0
                                    t: pal; text: I18n.tr("Delete")
                                    onClicked: {
                                        root.screenTimeRemoveCategory(categoryPanel.recordIndex)
                                        screenTimePane.editorMode = ""
                                    }
                                }
                            }
                        }
                        SequentialAnimation {
                            id: categoryReveal
                            PauseAnimation { duration: 25 }
                            NumberAnimation { target: categoryNameField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: categoryLimitField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: categoryKeywordsField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: categoryActions; property: "opacity"; to: 1; duration: 90; easing.type: Easing.OutCubic }
                        }
                        onExpandedChanged: {
                            if (!expanded) return
                            categoryNameField.opacity = 0
                            categoryLimitField.opacity = 0
                            categoryKeywordsField.opacity = 0
                            categoryActions.opacity = 0
                            categoryReveal.restart()
                        }
                    }
                }

                Component {
                    id: scheduleEditorComponent
                    Rectangle {
                        id: schedulePanel
                        property int recordIndex: -1
                        property bool expanded: false
                        width: parent ? parent.width : 0
                        implicitHeight: scheduleForm.implicitHeight + 28
                        radius: 11
                        color: pal.dark ? "#242426" : "#F1F2F4"
                        border.width: 1
                        border.color: pal.cardBorder
                        Column {
                            id: scheduleForm
                            x: 14; y: 14
                            width: parent.width - 28
                            spacing: 9
                            TextField {
                                id: scheduleNameField
                                width: parent.width; height: 38
                                text: screenTimePane.formName
                                placeholderText: I18n.tr("Schedule name")
                                placeholderTextColor: pal.text2
                                color: pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                selectByMouse: true; opacity: 0
                                onTextChanged: screenTimePane.formName = text
                                background: Rectangle { radius: 7; color: pal.dark ? "#303033" : "#FFFFFF"; border.width: 1; border.color: scheduleNameField.activeFocus ? pal.accent : pal.cardBorder }
                            }
                            Row {
                                width: parent.width; spacing: 8
                                TextField {
                                    id: scheduleStartField
                                    width: (parent.width - 8) / 2; height: 38
                                    text: screenTimePane.formStart
                                    placeholderText: I18n.tr("Start HH:MM")
                                    placeholderTextColor: pal.text2
                                    color: pal.text
                                    font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                    leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                    selectByMouse: true; opacity: 0
                                    onTextChanged: screenTimePane.formStart = text
                                    background: Rectangle { radius: 7; color: pal.dark ? "#303033" : "#FFFFFF"; border.width: 1; border.color: scheduleStartField.activeFocus ? pal.accent : pal.cardBorder }
                                }
                                TextField {
                                    id: scheduleEndField
                                    width: (parent.width - 8) / 2; height: 38
                                    text: screenTimePane.formEnd
                                    placeholderText: I18n.tr("End HH:MM")
                                    placeholderTextColor: pal.text2
                                    color: pal.text
                                    font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                    leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                    selectByMouse: true; opacity: 0
                                    onTextChanged: screenTimePane.formEnd = text
                                    background: Rectangle { radius: 7; color: pal.dark ? "#303033" : "#FFFFFF"; border.width: 1; border.color: scheduleEndField.activeFocus ? pal.accent : pal.cardBorder }
                                }
                            }
                            TextField {
                                id: scheduleDaysField
                                width: parent.width; height: 38
                                text: screenTimePane.formDays
                                placeholderText: I18n.tr("Days, for example Mon-Fri")
                                placeholderTextColor: pal.text2
                                color: pal.text
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13
                                leftPadding: 12; rightPadding: 12; topPadding: 7; bottomPadding: 7
                                selectByMouse: true; opacity: 0
                                onTextChanged: screenTimePane.formDays = text
                                background: Rectangle { radius: 7; color: pal.dark ? "#303033" : "#FFFFFF"; border.width: 1; border.color: scheduleDaysField.activeFocus ? pal.accent : pal.cardBorder }
                            }
                            Text {
                                visible: screenTimePane.formError !== "" && screenTimePane.editorMode === "schedule"
                                width: parent.width
                                text: screenTimePane.formError
                                wrapMode: Text.WordWrap
                                color: pal.danger
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11
                                opacity: visible ? 1 : 0
                                Behavior on opacity { NumberAnimation { duration: 130 } }
                            }
                            Row {
                                id: scheduleActions
                                spacing: 8; opacity: 0
                                SButton { t: pal; text: I18n.tr("Save"); onClicked: screenTimePane.saveEditor() }
                                SButton { t: pal; text: I18n.tr("Cancel"); onClicked: screenTimePane.editorMode = "" }
                                SButton {
                                    visible: schedulePanel.recordIndex >= 0
                                    t: pal; text: I18n.tr("Delete")
                                    onClicked: {
                                        root.screenTimeRemoveSchedule(schedulePanel.recordIndex)
                                        screenTimePane.editorMode = ""
                                    }
                                }
                            }
                        }
                        SequentialAnimation {
                            id: scheduleReveal
                            PauseAnimation { duration: 25 }
                            NumberAnimation { target: scheduleNameField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: scheduleStartField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            NumberAnimation { target: scheduleEndField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: scheduleDaysField; property: "opacity"; to: 1; duration: 70; easing.type: Easing.OutCubic }
                            PauseAnimation { duration: 28 }
                            NumberAnimation { target: scheduleActions; property: "opacity"; to: 1; duration: 90; easing.type: Easing.OutCubic }
                        }
                        onExpandedChanged: {
                            if (!expanded) return
                            scheduleNameField.opacity = 0
                            scheduleStartField.opacity = 0
                            scheduleEndField.opacity = 0
                            scheduleDaysField.opacity = 0
                            scheduleActions.opacity = 0
                            scheduleReveal.restart()
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Screen Time tracking")
                        subtitle: I18n.tr("Collect app and category usage when enabled")
                        SSwitch { t: pal; checked: root.screenTimeEnabled; onToggled: v => root.screenTimeEnabled = v }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("At a glance") }
                SCard {
                    t: pal
                    ScreenTimeWidget {
                        width: parent.width
                        height: 168
                        size: "medium"
                        style: "liquid"
                        preview: true
                        flat: true
                        fam: root.fontFamily
                        darkGlass: root.dockDark
                        totalText: root.screenTimeSummaryText()
                        hourlyValues: root.screenTimeChartSeries()
                        categories: root.screenTimeWidgetCategories()
                        topApps: root.screenTimeTopApps()
                        trackingEnabled: root.screenTimeEnabled
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Time Allowances") }
                SCard {
                    t: pal
                    Repeater {
                        model: root.screenTimePreferences.categories
                        delegate: Column {
                            required property var modelData
                            required property int index
                            width: parent.width
                            Rectangle { visible: index > 0; width: parent.width - 14; x: 14; height: visible ? 1 : 0; color: pal.sep }
                            SRow {
                                t: pal
                                title: modelData.name
                                subtitle: root.screenTimeFormatSeconds(root.screenTimeCategoryTotal(modelData.name)) + " / " + root.screenTimeFormatSeconds(Number(modelData.limitMinutes) * 60) + " " + I18n.tr("today")
                                SButton { t: pal; text: I18n.tr("View"); onClicked: screenTimePane.editCategory(index) }
                            }
                            Loader {
                                id: categoryEditorLoader
                                property bool expanded: screenTimePane.editorMode === "category" && screenTimePane.editorIndex === index
                                x: 14; width: parent.width - 28; clip: true
                                height: expanded && item ? item.implicitHeight : 0
                                opacity: expanded ? 1 : 0
                                sourceComponent: categoryEditorComponent
                                onLoaded: { item.recordIndex = index; item.expanded = expanded }
                                onExpandedChanged: if (item) item.expanded = expanded
                                Behavior on height { NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
                                Behavior on opacity { NumberAnimation { duration: 170; easing.type: Easing.OutCubic } }
                            }
                        }
                    }
                    Column {
                        width: parent.width
                        Rectangle { visible: root.screenTimePreferences.categories.length > 0; width: parent.width - 14; x: 14; height: visible ? 1 : 0; color: pal.sep }
                        SRow {
                            t: pal; title: I18n.tr("Add category")
                            SButton { t: pal; text: I18n.tr("New"); onClicked: screenTimePane.editCategory(-1) }
                        }
                        Loader {
                            property bool expanded: screenTimePane.editorMode === "category" && screenTimePane.editorIndex === -1
                            x: 14; width: parent.width - 28; clip: true
                            height: expanded && item ? item.implicitHeight : 0
                            opacity: expanded ? 1 : 0
                            sourceComponent: categoryEditorComponent
                            onLoaded: { item.recordIndex = -1; item.expanded = expanded }
                            onExpandedChanged: if (item) item.expanded = expanded
                            Behavior on height { NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
                            Behavior on opacity { NumberAnimation { duration: 170; easing.type: Easing.OutCubic } }
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Schedules") }
                SCard {
                    t: pal
                    Repeater {
                        model: root.screenTimePreferences.schedules
                        delegate: Column {
                            required property var modelData
                            required property int index
                            width: parent.width
                            Rectangle { visible: index > 0; width: parent.width - 14; x: 14; height: visible ? 1 : 0; color: pal.sep }
                            SRow {
                                t: pal
                                title: modelData.name
                                subtitle: modelData.days + " · " + modelData.start + " to " + modelData.end
                                Row {
                                    spacing: 8
                                    SButton { t: pal; text: I18n.tr("Edit"); onClicked: screenTimePane.editSchedule(index) }
                                    SSwitch { t: pal; checked: !!modelData.enabled; onToggled: v => root.screenTimeSetScheduleEnabled(index, v) }
                                }
                            }
                            Loader {
                                property bool expanded: screenTimePane.editorMode === "schedule" && screenTimePane.editorIndex === index
                                x: 14; width: parent.width - 28; clip: true
                                height: expanded && item ? item.implicitHeight : 0
                                opacity: expanded ? 1 : 0
                                sourceComponent: scheduleEditorComponent
                                onLoaded: { item.recordIndex = index; item.expanded = expanded }
                                onExpandedChanged: if (item) item.expanded = expanded
                                Behavior on height { NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
                                Behavior on opacity { NumberAnimation { duration: 170; easing.type: Easing.OutCubic } }
                            }
                        }
                    }
                    Column {
                        width: parent.width
                        Rectangle { visible: root.screenTimePreferences.schedules.length > 0; width: parent.width - 14; x: 14; height: visible ? 1 : 0; color: pal.sep }
                        SRow {
                            t: pal; title: I18n.tr("Add Schedule")
                            SButton { t: pal; text: I18n.tr("New"); onClicked: screenTimePane.editSchedule(-1) }
                        }
                        Loader {
                            property bool expanded: screenTimePane.editorMode === "schedule" && screenTimePane.editorIndex === -1
                            x: 14; width: parent.width - 28; clip: true
                            height: expanded && item ? item.implicitHeight : 0
                            opacity: expanded ? 1 : 0
                            sourceComponent: scheduleEditorComponent
                            onLoaded: { item.recordIndex = -1; item.expanded = expanded }
                            onExpandedChanged: if (item) item.expanded = expanded
                            Behavior on height { NumberAnimation { duration: 250; easing.type: Easing.OutCubic } }
                            Behavior on opacity { NumberAnimation { duration: 170; easing.type: Easing.OutCubic } }
                        }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Downtime") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Turn on downtime until tomorrow")
                        SSwitch { t: pal; checked: false }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Scheduled")
                        SSwitch { t: pal; checked: true }
                    }
                }

                SLabel { t: pal; header: true; text: I18n.tr("Parental Controls") }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Ask to Browse")
                        detail: screenTimePane.actionNoticeKey === "askBrowse" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Manage"); onClicked: screenTimePane.showActionNotice(I18n.tr("Ask to Browse coming soon"), "askBrowse") }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Ask to Buy")
                        detail: screenTimePane.actionNoticeKey === "askBuy" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Manage"); onClicked: screenTimePane.showActionNotice(I18n.tr("Ask to Buy coming soon"), "askBuy") }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Communication Limits")
                        detail: screenTimePane.actionNoticeKey === "communicationLimits" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Manage"); onClicked: screenTimePane.showActionNotice(I18n.tr("Communication Limits coming soon"), "communicationLimits") }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Communication Safety")
                        detail: screenTimePane.actionNoticeKey === "communicationSafety" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Manage"); onClicked: screenTimePane.showActionNotice(I18n.tr("Communication Safety coming soon"), "communicationSafety") }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Always Allowed")
                        detail: screenTimePane.actionNoticeKey === "alwaysAllowed" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Edit"); onClicked: screenTimePane.showActionNotice(I18n.tr("Always Allowed coming soon"), "alwaysAllowed") }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Screen Distance")
                        SSwitch { t: pal; checked: false }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Content & Privacy Restrictions")
                        detail: screenTimePane.actionNoticeKey === "contentPrivacy" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Manage"); onClicked: screenTimePane.showActionNotice(I18n.tr("Content & Privacy Restrictions coming soon"), "contentPrivacy") }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Lock Screen Time Settings")
                        subtitle: I18n.tr("Use a passcode to secure Screen Time settings")
                        SSwitch { t: pal; checked: true }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Share across devices")
                        subtitle: I18n.tr("Saved state only for now")
                        SSwitch { t: pal; checked: false }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Turn off App & Website Activity")
                        detail: screenTimePane.actionNoticeKey === "activityReset" ? screenTimePane.actionNotice : ""
                        SButton { t: pal; text: I18n.tr("Disable"); onClicked: screenTimePane.showActionNotice(I18n.tr("Activity reset flow coming soon"), "activityReset") }
                    }
                }
            }
        }

        // ── Lock Screen ──
        Component {
            id: paneLock
            Column {
                id: lockPane
                spacing: 10
                property string slot: "top"
                Component.onCompleted: slotGet.running = true
                Process { id: slotGet; command: ["sh", "-c", "jq -r '.mediaSlot // \"top\"' \"$HOME/.config/shell27-lock/settings.json\" 2>/dev/null || echo top"]
                          stdout: StdioCollector { onStreamFinished: lockPane.slot = text.trim() === "bottom" ? "bottom" : "top" } }
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Now Playing position")
                        subtitle: I18n.tr("You can also drag it on the lock screen")
                        SSegmented {
                            t: pal; model: ["Under Clock", "Above Password"]; segWidth: 110
                            current: lockPane.slot === "bottom" ? 1 : 0
                            onPicked: i => {
                                lockPane.slot = i === 1 ? "bottom" : "top";
                                Quickshell.execDetached(["sh", "-c", "mkdir -p \"$HOME/.config/shell27-lock\" && printf '{\\n  \"mediaSlot\": \"%s\"\\n}\\n' \"$1\" > \"$HOME/.config/shell27-lock/settings.json\"", "sh", lockPane.slot]);
                            }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Album background when the cover is enlarged")
                        SSwitch { t: pal; checked: root.bar ? root.bar.lockArtBackground : true; onToggled: v => { if (root.bar) root.bar.lockArtBackground = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("24-hour clock")
                        subtitle: I18n.tr("Shared with the menu bar clock")
                        SSwitch { t: pal; checked: root.bar ? root.bar.use24h : true; onToggled: v => { if (root.bar) root.bar.use24h = v; } }
                    }
                }
                // ── Clock ──
                // the clock fonts, loaded straight from their files so the previews never fall back to another face
                FontLoader { id: fNunito; source: "file://" + Quickshell.env("HOME") + "/.local/share/fonts/Nunito/Nunito.ttf" }
                FontLoader { id: fSerif; source: "file://" + Quickshell.env("HOME") + "/.local/share/fonts/NotoSerifDisplay/NotoSerifDisplay.ttf" }
                SLabel { t: pal; text: I18n.tr("Clock"); font.weight: Font.DemiBold; topPadding: 6 }
                SCard {
                    t: pal
                    // preset tiles
                    Item {
                        width: parent.width; height: 132
                        Row {
                            anchors.centerIn: parent
                            spacing: 10
                            Repeater {
                                model: [
                                    { id: "glass",   name: "Glass",   fam: fNunito.status === FontLoader.Ready ? fNunito.name : "Nunito", w: 680, tall: false, liquid: false },
                                    { id: "classic", name: "Classic", fam: fNunito.status === FontLoader.Ready ? fNunito.name : "Nunito",             w: 640, tall: false, liquid: false },
                                    { id: "serif",   name: "Serif",   fam: fSerif.status === FontLoader.Ready ? fSerif.name : "Noto Serif Display", w: 560, tall: false, liquid: false },
                                    { id: "liquid",  name: "Liquid",  fam: fNunito.status === FontLoader.Ready ? fNunito.name : "Nunito", w: 560, tall: false, liquid: true },
                                    { id: "thin",    name: "Thin",    fam: fNunito.status === FontLoader.Ready ? fNunito.name : "Nunito",             w: 220, tall: false, liquid: true }
                                ]
                                delegate: Column {
                                    id: tile
                                    required property var modelData
                                    readonly property bool sel: root.bar && root.bar.lockClockStyle === modelData.id
                                    spacing: 6
                                    Rectangle {
                                        width: 92; height: 92; radius: 14
                                        gradient: Gradient {
                                            GradientStop { position: 0; color: "#8C7A6B" }
                                            GradientStop { position: 1; color: "#3E3530" }
                                        }
                                        border.width: tile.sel ? 3 : 0; border.color: pal.accent
                                        Behavior on border.width { NumberAnimation { duration: 160 } }
                                        Text {
                                            anchors.centerIn: parent
                                            text: "9:41"
                                            font.family: Fonts.forWeight(Math.max(100, Math.min(900, tile.modelData.w)), tile.modelData.fam); font.pixelSize: tile.modelData.tall ? 40 : 30
                                            font.weight: Math.max(100, Math.min(900, tile.modelData.w))
                                            font.variableAxes: ({ "wght": tile.modelData.w })
                                            color: tile.modelData.liquid ? Qt.rgba(1, 1, 1, 0.22) : Qt.rgba(1, 1, 1, 0.78)
                                            style: tile.modelData.liquid ? Text.Outline : Text.Normal
                                            styleColor: Qt.rgba(1, 1, 1, 0.85)
                                        }
                                        MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: if (root.bar) root.bar.applyLockClockPreset(tile.modelData.id) }
                                    }
                                    Text { anchors.horizontalCenter: parent.horizontalCenter; text: I18n.tr(tile.modelData.name); color: tile.sel ? pal.accent : pal.text; font.family: root.fontForWeight((tile.sel ? Font.DemiBold : Font.Normal), pal.fam); font.pixelSize: 12; font.weight: tile.sel ? Font.DemiBold : Font.Normal }
                                }
                            }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Font")
                        SPopUp {
                            t: pal
                            model: ["Rounded", "Serif", "Default"]
                            readonly property var ids: ["rounded", "serif", "inter"]
                            current: Math.max(0, ids.indexOf(root.bar ? root.bar.lockClockFont : "rounded"))
                            onPicked: i => { if (root.bar) { root.bar.lockClockFont = ids[i]; root.bar.lockClockStyle = "custom"; } }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Weight")
                        SSlider {
                            t: pal; resetValue: 680; width: 220; from: 100; to: 1000; stepSize: 10
                            leftLabel: I18n.tr("Thin"); rightLabel: I18n.tr("Heavy")
                            value: root.bar ? root.bar.lockClockWeight : 680
                            onMoved: v => { if (root.bar) { root.bar.lockClockWeight = Math.round(v); root.bar.lockClockStyle = "custom"; } }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Style")
                        subtitle: I18n.tr("Solid glows with a hint of the wallpaper; Glass is Liquid Glass that catches the light")
                        SSegmented {
                            t: pal; model: ["Solid", "Glass"]; segWidth: 80
                            current: root.bar && root.bar.lockClockMaterial === "solid" ? 0 : 1
                            onPicked: i => { if (root.bar) { root.bar.lockClockMaterial = i === 0 ? "solid" : "glass"; root.bar.lockClockStyle = "custom"; } }
                        }
                    }
                    SRow {
                        t: pal; title: root.bar && root.bar.lockClockMaterial === "solid" ? I18n.tr("Brightness") : I18n.tr("Glass")
                        SSlider {
                            t: pal; resetValue: 0.6; width: 220; from: 0; to: 1
                            leftLabel: root.bar && root.bar.lockClockMaterial === "solid" ? I18n.tr("Subtle") : I18n.tr("Clear")
                            rightLabel: root.bar && root.bar.lockClockMaterial === "solid" ? I18n.tr("Bright") : I18n.tr("Frosted")
                            value: root.bar ? root.bar.lockClockIntensity : 0.6
                            onMoved: v => { if (root.bar) { root.bar.lockClockIntensity = v; root.bar.lockClockStyle = "custom"; } }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Color")
                        Row {
                            spacing: 8
                            Repeater {
                                model: ["#FFFFFF", "#FFE7C2", "#FFC2D6", "#D9C8FF", "#BFE3FF", "#C6F2D6", "#FFF3A8"]
                                delegate: Rectangle {
                                    required property string modelData
                                    readonly property bool sel: root.bar && root.bar.lockClockTint.toUpperCase() === modelData
                                    width: 22; height: 22; radius: 11
                                    color: modelData
                                    border.width: sel ? 2.5 : 1
                                    border.color: sel ? pal.accent : Qt.rgba(0, 0, 0, 0.2)
                                    scale: swMa.pressed ? 0.88 : 1
                                    Behavior on scale { NumberAnimation { duration: 200; easing.type: Easing.OutQuint } }
                                    MouseArea { id: swMa; anchors.fill: parent; anchors.margins: -3; cursorShape: Qt.PointingHandCursor; onClicked: if (root.bar) root.bar.lockClockTint = parent.modelData }
                                }
                            }
                        }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Date")
                        SSegmented {
                            t: pal; model: ["Friday, October 16", "Fri Oct 16"]; segWidth: 130
                            current: root.bar && root.bar.lockClockDate === "short" ? 1 : 0
                            onPicked: i => { if (root.bar) { root.bar.lockClockDate = i === 1 ? "short" : "long"; root.bar.lockClockStyle = "custom"; } }
                        }
                    }
                }
                Row {
                    spacing: 8
                    // a 6-second look at the lock screen (no real lock) with the settings above
                    SButton {
                        t: pal; text: I18n.tr("Preview")
                        onClicked: {
                            var b = root.bar;
                            var cfg = JSON.stringify({ f: b.lockClockFont, w: b.lockClockWeight, m: b.lockClockMaterial, i: b.lockClockIntensity, c: b.lockClockTint, d: b.lockClockDate });
                            Quickshell.execDetached(["sh", "-c", "SHELL27LOCK_PREVIEW=1 SHELL27LOCK_CLOCK=\"$1\" timeout 6 qs -c shell27 >/dev/null 2>&1", "sh", cfg]);
                        }
                    }
                    SButton { t: pal; text: I18n.tr("Lock Screen Now"); onClicked: { prefsWindow.visible = false; Quickshell.execDetached(["sh", "-c", "pgrep -f -- \"-c [M]acLock\" >/dev/null 2>&1 || qs -c shell27-lock"]); } }
                }
            }
        }

        // ── Users & Groups ──
        Component {
            id: paneUsers
            Column {
                spacing: 14
                Item {
                    width: parent.width; height: 120
                    Item {
                        id: upic
                        anchors.horizontalCenter: parent.horizontalCenter
                        width: 84; height: 84
                        property int ver: 0
                        Item { id: upMask; anchors.fill: parent; visible: false; layer.enabled: true; Rectangle { anchors.fill: parent; radius: width / 2; color: "black" } }
                        Rectangle { anchors.fill: parent; radius: width / 2; color: pal.ctrl }
                        Image {
                            anchors.fill: parent; cache: false; fillMode: Image.PreserveAspectCrop; sourceSize: Qt.size(200, 200)
                            source: "file://" + Quickshell.env("HOME") + "/.face?" + upic.ver
                            layer.enabled: true; layer.effect: MultiEffect { maskEnabled: true; maskSource: upMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                        }
                    }
                    Text { anchors.top: upic.bottom; anchors.topMargin: 8; anchors.horizontalCenter: parent.horizontalCenter; text: root.userName; color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 17; font.weight: Font.DemiBold }
                }
                SCard {
                    t: pal
                    SRow { t: pal; title: I18n.tr("Full name"); Text { text: root.userName; color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13 } }
                    SRow { t: pal; title: I18n.tr("Account name"); Text { text: Quickshell.env("USER"); color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13 } }
                    SRow { t: pal; title: I18n.tr("Home folder"); Text { text: Quickshell.env("HOME"); color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 13 } }
                    SRow {
                        t: pal; title: I18n.tr("Picture")
                        subtitle: I18n.tr("Used on the lock screen and here")
                        SButton {
                            t: pal; text: I18n.tr("Change…")
                            onClicked: picProc.running = true
                        }
                    }
                }
                Process {
                    id: picProc
                    command: ["sh", "-c", "f=$(zenity --file-selection --title='Choose a picture' --file-filter='Images | *.png *.jpg *.jpeg *.webp' 2>/dev/null || kdialog --getopenfilename \"$HOME/Pictures\" 'image/png image/jpeg image/webp' 2>/dev/null); [ -n \"$f\" ] && magick \"$f\" -resize 512x512^ -gravity center -extent 512x512 \"$HOME/.face\" && echo ok"]
                    stdout: StdioCollector { onStreamFinished: if (text.indexOf("ok") >= 0) upic.ver++ }
                }
            }
        }

        // ── Keyboard ──
        Component {
            id: paneKeyboard
            Column {
                spacing: 10
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Key repeat rate")
                        SSlider { t: pal; resetValue: 35; leftLabel: I18n.tr("Slow"); rightLabel: I18n.tr("Fast"); from: 10; to: 80; value: root.bar ? root.bar.kbRepeatRate : 35; onMoved: v => { if (root.bar) root.bar.kbRepeatRate = Math.round(v); } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Delay until repeat")
                        SSlider { t: pal; resetValue: 0.846; leftLabel: I18n.tr("Long"); rightLabel: I18n.tr("Short"); from: 0; to: 1; value: root.bar ? 1 - (root.bar.kbRepeatDelay - 150) / 650 : 0.6; onMoved: v => { if (root.bar) root.bar.kbRepeatDelay = Math.round(150 + (1 - v) * 650); } }
                    }
                }
                SLabel { t: pal; text: I18n.tr("Layout: ") + "us" + ". Changes apply right away." }
            }
        }

        // ── Mouse ──
        Component {
            id: paneMouse
            Column {
                spacing: 10
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Tracking speed")
                        SSlider { t: pal; resetValue: 0; leftLabel: I18n.tr("Slow"); rightLabel: I18n.tr("Fast"); from: -1; to: 1; value: root.bar ? root.bar.mouseSens : 0; onMoved: v => { if (root.bar) root.bar.mouseSens = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Natural scrolling")
                        subtitle: I18n.tr("Content tracks finger movement")
                        SSwitch { t: pal; checked: root.bar ? root.bar.mouseNatural : false; onToggled: v => { if (root.bar) root.bar.mouseNatural = v; } }
                    }
                }
            }
        }

        // ── Trackpad ──
        Component {
            id: paneTrackpad
            Column {
                spacing: 10
                SCard {
                    t: pal
                    SRow {
                        t: pal; title: I18n.tr("Tap to click")
                        SSwitch { t: pal; checked: root.bar ? root.bar.tpTap : true; onToggled: v => { if (root.bar) root.bar.tpTap = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Natural scrolling")
                        SSwitch { t: pal; checked: root.bar ? root.bar.tpNatural : true; onToggled: v => { if (root.bar) root.bar.tpNatural = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Ignore trackpad while typing")
                        SSwitch { t: pal; checked: root.bar ? root.bar.tpDwt : true; onToggled: v => { if (root.bar) root.bar.tpDwt = v; } }
                    }
                    SRow {
                        t: pal; title: I18n.tr("Scrolling speed")
                        SSlider { t: pal; resetValue: 0.7; leftLabel: I18n.tr("Slow"); rightLabel: I18n.tr("Fast"); from: 0.2; to: 2; value: root.bar ? root.bar.tpScroll : 0.7; onMoved: v => { if (root.bar) root.bar.tpScroll = v; } }
                    }
                }
            }
        }

        // ── Wallpaper ──
        Component {
            id: paneWallpaper
            Column {
                id: wpPane
                spacing: 10
                property int filter: 0          // 0 all, 1 pictures, 2 animated, 3 favourites
                property string searchText: ""
                readonly property var files: root.bar ? root.bar.wpFiles : []
                readonly property var shown: {
                    var out = [], f = files, q = searchText.trim().toLowerCase();
                    for (var i = 0; i < f.length; i++) {
                        var typeMatch = filter === 0 || (filter === 1 && !f[i].video) || (filter === 2 && f[i].video) || (filter === 3 && f[i].fav);
                        var textMatch = q === "" || f[i].name.toLowerCase().indexOf(q) >= 0;
                        if (typeMatch && textMatch) out.push(f[i]);
                    }
                    return out;
                }
                readonly property string curVideo: root.bar ? root.bar.wallpaperVideo : ""
                readonly property string curStill: root.bar ? root.bar.wallpaperPath : root.wallpaperPath
                readonly property string curPath: curVideo !== "" ? curVideo : curStill
                readonly property string curPreview: (root.bar && curVideo !== "") ? (root.bar.wpPreviews[curVideo] || "") : ""
                function nameOf(p) { var n = p.substring(p.lastIndexOf("/") + 1); var k = n.lastIndexOf("."); return k > 0 ? n.substring(0, k) : n; }
                Component.onCompleted: if (root.bar) root.bar.wpRefresh()

                // current wallpaper, big, playing if it's animated
                SCard {
                    t: pal
                    Item {
                        width: parent.width
                        height: 190
                        Item {
                            id: curBox
                            x: 14; y: 14
                            width: 256; height: 160
                            Item {
                                id: curMask
                                anchors.fill: parent; visible: false
                                layer.enabled: true; layer.smooth: true
                                Rectangle { anchors.fill: parent; radius: 10; color: "black" }
                            }
                            Item {
                                anchors.fill: parent
                                layer.enabled: true; layer.smooth: true
                                layer.effect: MultiEffect { maskEnabled: true; maskSource: curMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                                Rectangle { anchors.fill: parent; color: pal.ctrl }
                                Image {
                                    id: previewWallpaper
                                    anchors.fill: parent
                                    source: wpPane.curStill !== "" ? "file://" + wpPane.curStill : ""
                                    sourceSize.width: 520
                                    fillMode: Image.PreserveAspectCrop
                                    asynchronous: String(source).indexOf("image://") !== 0; smooth: true
                                }
                                Loader {
                                    anchors.fill: parent
                                    active: wpPane.curVideo !== "" && prefsWindow.visible && wpPane.curPreview !== ""
                                    sourceComponent: AnimatedImage {
                                        source: "file://" + wpPane.curPreview
                                        fillMode: Image.PreserveAspectCrop
                                        asynchronous: String(source).indexOf("image://") !== 0; cache: false; playing: true
                                    }
                                }
                            }
                            Rectangle { anchors.fill: parent; radius: 10; color: "transparent"; border.width: 1; border.color: pal.cardBorder }
                        }
                        Column {
                            x: curBox.x + curBox.width + 18
                            anchors.verticalCenter: curBox.verticalCenter
                            width: parent.width - x - 14
                            spacing: 6
                            Text {
                                width: parent.width; elide: Text.ElideRight
                                text: wpPane.curPath !== "" ? wpPane.nameOf(wpPane.curPath) : I18n.tr("No wallpaper")
                                color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 15; font.weight: Font.DemiBold
                            }
                            Text {
                                width: parent.width
                                text: wpPane.curVideo !== "" ? I18n.tr("Animated wallpaper") : I18n.tr("Picture")
                                color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12
                            }
                            Text {
                                width: parent.width; wrapMode: Text.WordWrap
                                visible: wpPane.curVideo !== ""
                                text: I18n.tr("Plays on every display and pauses behind fullscreen windows. The Liquid Glass and the lock screen use it too.")
                                color: pal.text3; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11
                            }
                            Row {
                                spacing: 8
                                topPadding: 4
                                SButton { t: pal; text: I18n.tr("Open Folder"); onClicked: Quickshell.execDetached(["xdg-open", root.bar ? root.bar.wpDirEff : ""]) }
                                SButton { t: pal; text: I18n.tr("Refresh"); onClicked: if (root.bar) root.bar.wpRefresh() }
                            }
                        }
                    }
                }

                SCard {
                    t: pal
                    visible: wpPane.curVideo !== "" || (root.bar && root.bar.liveWallGlass)
                    SRow {
                        t: pal
                        title: I18n.tr("Animated wallpaper in glass")
                        subtitle: I18n.tr("Play the animated wallpaper inside the Liquid Glass in real time. Off by default: the glass refracts a still frame and uses no video memory.")
                        SSwitch {
                            t: pal
                            checked: root.bar ? root.bar.liveWallGlass : false
                            onToggled: v => { if (root.bar) root.bar.liveWallGlass = v; }
                        }
                    }
                }

                // macOS: a wallpaper that comes in light and dark versions gets an appearance picker
                SCard {
                    t: pal
                    visible: root.bar && root.bar.wpHasPair
                    SRow {
                        t: pal
                        title: I18n.tr("Appearance")
                        subtitle: {
                            var a = root.bar ? root.bar.wallpaperAppearance : "auto";
                            return a === "auto" ? "Follows Light / Dark Mode"
                                 : a === "dynamic" ? "Changes through the day: light by day, dark at night, blending at sunrise and sunset"
                                 : a === "light" ? "Always the light version" : "Always the dark version";
                        }
                        SSegmented {
                            t: pal
                            model: ["Automatic", "Light", "Dark", "Dynamic"]
                            segWidth: 78
                            current: ["auto", "light", "dark", "dynamic"].indexOf(root.bar ? root.bar.wallpaperAppearance : "auto")
                            onPicked: i => { if (root.bar) root.bar.wallpaperAppearance = ["auto", "light", "dark", "dynamic"][i]; }
                        }
                    }
                }

                Item {
                    width: parent.width; height: 30
                    SLabel { t: pal; header: true; width: 200; anchors.verticalCenter: parent.verticalCenter; text: I18n.tr("Wallpapers"); topPadding: 0 }
                    SSegmented {
                        t: pal
                        anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
                        model: ["All", "Pictures", "Animated", "★ Favourites"]
                        segWidth: 88
                        current: wpPane.filter
                        onPicked: i => wpPane.filter = i
                    }
                }

                Rectangle {
                    width: parent.width
                    height: 36
                    radius: 10
                    color: pal.ctrl
                    border.width: 1
                    border.color: wpSearchInput.activeFocus ? pal.accent : pal.cardBorder
                    Row {
                        anchors.fill: parent
                        anchors.leftMargin: 12
                        anchors.rightMargin: 8
                        spacing: 8
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            text: "⌕"
                            color: pal.text3
                            font.family: Fonts.forWeight(Font.Normal, pal.fam); font.pixelSize: 19
                        }
                        Item {
                            width: parent.width - 52
                            height: parent.height
                            TextInput {
                                id: wpSearchInput
                                anchors.fill: parent
                                verticalAlignment: TextInput.AlignVCenter
                                color: pal.text
                                selectionColor: pal.textHighlight
                                font.family: root.fontForWeight(Font.Normal, pal.fam)
                                font.pixelSize: 12
                                clip: true
                                selectByMouse: true
                                onTextChanged: wpPane.searchText = text
                            }
                            Text {
                                anchors.fill: parent
                                verticalAlignment: Text.AlignVCenter
                                text: I18n.tr("Search wallpapers")
                                color: pal.text3
                                font.family: root.fontForWeight(Font.Normal, pal.fam)
                                font.pixelSize: 12
                                visible: wpSearchInput.text === "" && !wpSearchInput.activeFocus
                                MouseArea { anchors.fill: parent; onClicked: wpSearchInput.forceActiveFocus() }
                            }
                        }
                        Text {
                            anchors.verticalCenter: parent.verticalCenter
                            visible: wpSearchInput.text !== ""
                            text: "×"
                            color: pal.text2
                            font.family: Fonts.forWeight(Font.Normal, pal.fam); font.pixelSize: 18
                            MouseArea {
                                anchors.fill: parent
                                anchors.margins: -6
                                onClicked: { wpSearchInput.clear(); wpSearchInput.forceActiveFocus(); }
                            }
                        }
                    }
                }

                GridView {
                    id: wpFlow
                    width: parent.width
                    cellWidth: Math.floor((width - 20) / 3)
                    cellHeight: Math.round(cellWidth * 0.625) + 32
                    height: Math.min(contentHeight, cellHeight * 3)
                    clip: true
                    boundsBehavior: Flickable.StopAtBounds
                    model: wpPane.shown
                    ScrollBar.vertical: ScrollBar {
                        policy: ScrollBar.AsNeeded
                        width: 6
                        background: Rectangle {
                            color: pal.cardBorder
                            radius: 3
                            opacity: 0.45
                        }
                        contentItem: Rectangle {
                            color: pal.text3
                            radius: 3
                        }
                    }
                    delegate: Item {
                            id: wt
                            required property var modelData
                            width: wpFlow.cellWidth
                            height: wpFlow.cellHeight
                            readonly property bool cur: modelData.video ? wpPane.curVideo === modelData.path
                                                                        : (wpPane.curVideo === "" && wpPane.curStill === modelData.path)
                            Item {
                                id: wtBox
                                x: 5; y: 5
                                width: parent.width - 10; height: parent.height - 32
                                scale: wtMa.pressed ? 0.98 : 1
                                Item {
                                    id: wtMask
                                    anchors.fill: parent; visible: false
                                    layer.enabled: true; layer.smooth: true
                                    Rectangle { anchors.fill: parent; radius: 9; color: "black" }
                                }
                                Item {
                                    anchors.fill: parent
                                    layer.enabled: true; layer.smooth: true
                                    layer.effect: MultiEffect { maskEnabled: true; maskSource: wtMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                                    Rectangle { anchors.fill: parent; color: pal.ctrl }
                                    Image {
                                        anchors.fill: parent
                                        source: "file://" + (wt.modelData.video ? wt.modelData.thumb : wt.modelData.path)
                                        sourceSize.width: 260
                                        fillMode: Image.PreserveAspectCrop
                                        asynchronous: String(source).indexOf("image://") !== 0; smooth: true
                                        opacity: status === Image.Ready ? 1 : 0
                                        Behavior on opacity { NumberAnimation { duration: 250 } }
                                    }
                                    Loader {
                                        anchors.fill: parent
                                        active: wt.modelData.video && wt.modelData.preview !== "" && wtMa.containsMouse
                                        sourceComponent: AnimatedImage {
                                            source: "file://" + wt.modelData.preview
                                            fillMode: Image.PreserveAspectCrop
                                            asynchronous: String(source).indexOf("image://") !== 0; cache: false; playing: true
                                        }
                                    }
                                    Rectangle {
                                        visible: wt.modelData.video
                                        x: 6; y: 6
                                        width: wtBadge.implicitWidth + 12; height: 18; radius: 9
                                        color: Qt.rgba(0, 0, 0, 0.5)
                                        Text {
                                            id: wtBadge
                                            anchors.centerIn: parent
                                            text: I18n.tr("\u25B6  Animated")
                                            color: "white"; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 9; font.weight: Font.DemiBold
                                        }
                                    }
                                }
                                Rectangle {
                                    anchors.fill: parent; anchors.margins: wt.cur ? -3 : 0
                                    radius: wt.cur ? 12 : 9
                                    color: "transparent"
                                    border.width: wt.cur ? 2.5 : 1
                                    border.color: wt.cur ? pal.accent : pal.cardBorder
                                }
                                MouseArea {
                                    id: wtMa
                                    anchors.fill: parent
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    onClicked: if (root.bar) root.bar.wpApply(wt.modelData.path)
                                }
                                    Rectangle {
                                        anchors.right: parent.right; anchors.top: parent.top
                                        anchors.margins: 7
                                        width: 26; height: 26; radius: 13
                                        visible: wt.modelData.fav || wtMa.containsMouse || wtFavMa.containsMouse
                                        color: Qt.rgba(0, 0, 0, wtFavMa.containsMouse ? 0.72 : 0.52)
                                        Text {
                                            anchors.centerIn: parent
                                            text: wt.modelData.fav ? "★" : "☆"
                                            color: wt.modelData.fav ? "#ffd60a" : "white"
                                            font.family: Fonts.forWeight(Font.Normal, pal.fam); font.pixelSize: 16
                                        }
                                        MouseArea {
                                            id: wtFavMa
                                            anchors.fill: parent
                                            hoverEnabled: true
                                            onClicked: if (root.bar) root.bar.wpToggleFav(wt.modelData.path)
                                        }
                                    }
                            }
                            Text {
                                anchors.bottom: parent.bottom
                                x: 5
                                width: parent.width - 10
                                horizontalAlignment: Text.AlignHCenter
                                elide: Text.ElideMiddle
                                text: wt.modelData.name
                                color: wt.cur ? pal.text : pal.text2
                                font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11
                            }
                    }
                }
                SLabel {
                    t: pal
                    visible: wpPane.shown.length === 0
                    text: wpPane.searchText.trim() !== "" ? I18n.tr("No wallpapers match “") + wpPane.searchText + "”."
                        : wpPane.filter === 2 ? "No animated wallpapers yet. Drop .mp4 / .webm videos into " + (root.bar ? root.bar.wpDirEff : "~/Pictures/Wallpapers") + "."
                                              : I18n.tr("Nothing here yet.")
                }
                SLabel { t: pal; text: I18n.tr("Tip: Ctrl+Alt+W opens the quick wallpaper picker, which shows animated wallpapers too.") }
            }
        }

        Component {
            id: paneAbout
            Column {
                id: aboutCol
                spacing: 10
                property bool armed: false
                Timer { id: disarm; interval: 3000; onTriggered: aboutCol.armed = false }

                SCard {
                    t: pal
                    Item {
                        width: parent.width
                        height: 176
                        Image {
                            x: (parent.width - width) / 2
                            y: 16
                            width: 84; height: 84
                            source: Qt.resolvedUrl(root.darkMode ? "../assets/apple-logo-white.svg" : "../assets/apple-logo-black.svg")
                            sourceSize.width: 256; sourceSize.height: 256
                            fillMode: Image.PreserveAspectFit
                            smooth: true; mipmap: true
                        }
                        Text {
                            y: 108
                            width: parent.width
                            horizontalAlignment: Text.AlignHCenter
                            text: "shell27"
                            color: pal.text
                            font.family: root.fontForWeight(Font.DemiBold, pal.fam)
                            font.pixelSize: 21
                            font.weight: Font.DemiBold
                        }
                        Text {
                            y: 138
                            width: parent.width
                            horizontalAlignment: Text.AlignHCenter
                            text: I18n.tr("Version 0.5.7 \u2022 Hyprland \u2022 Quickshell")
                            color: pal.text2
                            font.family: root.fontForWeight(Font.Normal, pal.fam)
                            font.pixelSize: 12
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Configuration")
                        Text {
                            text: "~/.config/macdock"
                            color: pal.text2
                            font.family: root.fontForWeight(Font.Normal, pal.fam)
                            font.pixelSize: 13
                        }
                    }
                    SRow {
                        t: pal
                        title: I18n.tr("Open configuration folder")
                        SButton {
                            t: pal
                            text: I18n.tr("Open")
                            onClicked: Quickshell.execDetached(["xdg-open", root.configDir])
                        }
                    }
                }

                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Install dependencies")
                        subtitle: I18n.tr("Installs everything shell27 uses (Quickshell, awww, mpvpaper, ffmpeg, wf-recorder, fonts, icons…) with your package manager, in a terminal")
                        SButton {
                            t: pal
                            text: I18n.tr("Install\u2026")
                            onClicked: {
                                var inst = Quickshell.env("HOME") + "/.local/share/shell27/install.sh";
                                var term = root.bar ? root.bar.terminal : "kitty";
                                Quickshell.execDetached(["sh", "-c", term + " -e sh -c '\"$0\" --deps-only; echo; echo Press Enter to close; read x'", inst]);
                            }
                        }
                    }
                }
                SCard {
                    t: pal
                    SRow {
                        t: pal
                        title: I18n.tr("Reset shell27")
                        subtitle: I18n.tr("Restore every setting to its default (appearance, Dock, Menu Bar, widgets, lock screen, input). Pinned apps and your widgets' layout are kept.")
                        SButton {
                            t: pal
                            text: aboutCol.armed ? I18n.tr("Click to Confirm") : I18n.tr("Reset\u2026")
                            onClicked: {
                                if (aboutCol.armed) { aboutCol.armed = false; root.resetSettings(); }
                                else { aboutCol.armed = true; disarm.restart(); }
                            }
                        }
                    }
                }

                // ── Credits ──
                SLabel { t: pal; header: true; text: I18n.tr("Credits") }
                SCard {
                    t: pal
                    Repeater {
                        model: [
                            {
                                img: "../assets/credits/rxvirex.jpg",
                                name: "Rxvirex",
                                gh: "hnpf",
                                role: "Fork maintainer — UI redesign, Siri, Apple Intelligence, Audio & Comms hub, System Monitor, revamped Settings, new fonts, and fixed tons of crashes & bug fixes."
                            },
                            {
                                img: "../assets/credits/0-ss.jpg",
                                name: "Rickky",
                                gh: "0-ss",
                                role: "Original creator — menu bar, Dock, Liquid Glass effects, widgets, and core architecture."
                            },
                            {
                                img: "../assets/credits/vsoultann.png",
                                name: "vSuol",
                                gh: "vsoultann",
                                role: "Contributor — Settings app improvements and bug fixes."
                            }
                        ]
                        delegate: Item {
                            id: cr
                            required property var modelData
                            width: parent.width; height: 72
                            Rectangle { visible: cr.y > 0.5; x: 14; width: parent.width - 14; height: 1; color: pal.sep }
                            Item {
                                id: crPic
                                x: 14; anchors.verticalCenter: parent.verticalCenter
                                width: 44; height: 44
                                Item { id: crMask; anchors.fill: parent; visible: false; layer.enabled: true; Rectangle { anchors.fill: parent; radius: width / 2; color: "black" } }
                                Image {
                                    anchors.fill: parent
                                    source: Qt.resolvedUrl(cr.modelData.img)
                                    sourceSize: Qt.size(96, 96)
                                    fillMode: Image.PreserveAspectCrop; smooth: true; mipmap: true
                                    layer.enabled: true
                                    layer.effect: MultiEffect { maskEnabled: true; maskSource: crMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                                }
                                Rectangle { anchors.fill: parent; radius: width / 2; color: "transparent"; border.width: 1; border.color: pal.cardBorder }
                            }
                            Column {
                                x: 70; anchors.verticalCenter: parent.verticalCenter
                                width: parent.width - 70 - 90
                                spacing: 2
                                Text { text: cr.modelData.name; color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 13; font.weight: Font.DemiBold }
                                Text { width: parent.width; text: I18n.tr(cr.modelData.role); wrapMode: Text.WordWrap; color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11 }
                            }
                            Text {
                                anchors.right: parent.right; anchors.rightMargin: 14; anchors.verticalCenter: parent.verticalCenter
                                text: "@" + cr.modelData.gh
                                color: pal.accent; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12
                                font.underline: crMa.containsMouse
                                MouseArea { id: crMa; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: Quickshell.execDetached(["xdg-open", "https://github.com/" + cr.modelData.gh]) }
                            }
                        }
                    }
                }
                Text {
                    width: parent.width
                    horizontalAlignment: Text.AlignHCenter
                    topPadding: 4
                    text: I18n.tr("Designed with the help of many.\nRecreated on Linux by people who couldn't afford a mac.")
                    color: pal.text3; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 11
                }

                // (keep scrolling…)
                Item { width: 1; height: 900 }

                // ── AppleCare+ — nobody asked. The button does nothing. ──
                SCard {
                    t: pal
                    Item {
                        width: parent.width; height: 214
                        Image {
                            anchors.horizontalCenter: parent.horizontalCenter; y: 16
                            width: 36; height: 36
                            source: Qt.resolvedUrl(pal.dark ? "../assets/apple-logo-white.svg" : "../assets/apple-logo-black.svg")
                            sourceSize: Qt.size(72, 72); fillMode: Image.PreserveAspectFit; smooth: true
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter; y: 64
                            text: I18n.tr("Protect your Mac with AppleCare+")
                            color: pal.text; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 17; font.weight: Font.DemiBold
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter; y: 90
                            width: parent.width - 60; horizontalAlignment: Text.AlignHCenter; wrapMode: Text.WordWrap
                            text: I18n.tr("Unlimited repairs for accidental damage, 24/7 priority access to Apple experts, and battery service coverage. Same price as for a MacBook Pro.")
                            color: pal.text2; font.family: root.fontForWeight(Font.Normal, pal.fam); font.pixelSize: 12
                        }
                        Text {
                            anchors.horizontalCenter: parent.horizontalCenter; y: 136
                            text: I18n.tr("$279.00 for 3 years or $99.99/yr.")
                            color: pal.text; font.family: root.fontForWeight(Font.Medium, pal.fam); font.pixelSize: 13; font.weight: Font.Medium
                        }
                        Rectangle {
                            anchors.horizontalCenter: parent.horizontalCenter; y: 166
                            width: 150; height: 32; radius: 16
                            color: careMa.pressed ? Qt.darker(pal.accent, 1.15) : pal.accent
                            scale: careMa.pressed ? 0.96 : 1
                            Behavior on scale { NumberAnimation { duration: 180; easing.type: Easing.OutQuint } }
                            Text { anchors.centerIn: parent; text: I18n.tr("Add AppleCare+"); color: "white"; font.family: root.fontForWeight(Font.DemiBold, pal.fam); font.pixelSize: 13; font.weight: Font.DemiBold }
                            MouseArea { id: careMa; anchors.fill: parent; cursorShape: Qt.PointingHandCursor }
                        }
                    }
                }
            }
        }
    }

    readonly property real effMag: magnificationEnabled ? magnification : 1
    function screenTimeSummaryText() {
        var t = Number(root.screenTimeData && root.screenTimeData.totalSeconds ? root.screenTimeData.totalSeconds : 0);
        return root.screenTimeFormatSeconds(t);
    }
    // hover labels and the right-click menu scale with the Dock (52 px icons = the reference size)
    readonly property real labelK: Math.max(0.7, Math.min(2.2, iconSize / 52))
    readonly property int bgHeight: iconSize + topPad + bottomPad
    readonly property int sepWidth: 9
    readonly property real magRadius: (iconSize + spacing) * 2.6
    readonly property int menuRoom: 300
    readonly property int windowHeight: Math.ceil(margin + bgHeight + iconSize * (effMag - 1) + 72 + menuRoom)
    readonly property int maxWindowHeight: Math.ceil(40 + (128 + topPad + bottomPad) + 128 * 1.5 + 72 + menuRoom)
    property int settledExclusiveZone: hideMode === "never" ? bgHeight + margin : 0
    readonly property int targetExclusiveZone: hideMode === "never" ? bgHeight + margin : 0
    onTargetExclusiveZoneChanged: {
        if (!settingsReady) settledExclusiveZone = targetExclusiveZone;
        else ezTimer.restart();
    }
    Timer { id: ezTimer; interval: 250; onTriggered: root.settledExclusiveZone = root.targetExclusiveZone }
    readonly property string configDir: Quickshell.env("HOME") + "/.config/macdock"

    property var items: []
    property int appCount: 0
    property int sepCount: 0
    readonly property real totalW0: Math.max(0, appCount * (iconSize + spacing) + sepCount * (sepWidth + spacing) - spacing)
    property var launching: ({})
    property var knownKeys: ({})
    // the Dock's cells live in a keyed ListModel updated in place: a cell is only created when its item appears and
    // only destroyed after it has animated out — every other cell (and its live window preview) keeps running
    property var itemMap: ({})
    ListModel { id: dockModel }
    function syncModel(list) {
        var m = dockModel;
        for (var i = 0; i < list.length; i++) {
            var k = list[i].key;
            if (i < m.count && m.get(i).key === k) continue;
            var j = -1;
            for (var x = i + 1; x < m.count; x++) if (m.get(x).key === k) { j = x; break; }
            if (j >= 0) m.move(j, i, 1); else m.insert(i, { key: k });
        }
        while (m.count > list.length) m.remove(m.count - 1);
    }
    property var leaving: ({})          // key → time it started leaving
    readonly property int leaveMs: 340
    Timer { id: leaveTimer; interval: root.leaveMs + 30; onTriggered: root.rebuild() }
    property string lastSig: ""

    // ───────────── LOGIC ─────────────
    function openPrefs(pane) {
        if (!settingsEnabled) return;
        if (bar) {
            darkMode = bar.darkMode;
            appearanceMode = bar.appearanceMode;
        }
        if (pane !== undefined && pane !== "") {
            for (var i = 0; i < prefsWindow.panes.length; i++)
                if (prefsWindow.panes[i].id === pane) { prefsWindow.go(i); break; }
        }
        prefsWindow.visible = true;
        prefsWindow.requestActivate();
    }

    function togglePrefs(pane) {
        if (prefsWindow.visible) prefsWindow.visible = false;
        else openPrefs(pane);
    }

    function resetPins() {
        pinned = defaultPinned;
        store.setText(JSON.stringify(defaultPinned.slice(), null, 2));
        rebuild();
    }

    function resetSettings() {
        dockEnabled = true;
        settingsEnabled = true;
        if (bar) {
            bar.resetSettings();
            bar.uiSounds = true; bar.gamingMode = false; bar.gamingAuto = true; bar.lockArtBackground = true;
            bar.applyLockClockPreset("glass");
            bar.wallpaperAppearance = "auto"; bar.notifDnd = false; bar.nightOn = false; bar.keepAwake = false;
            bar.kbRepeatRate = 35; bar.kbRepeatDelay = 250; bar.mouseSens = 0; bar.mouseNatural = false;
            bar.tpNatural = true; bar.tpTap = true; bar.tpDwt = true; bar.tpScroll = 0.7;
        }
        if (hub && hub.widgets) { hub.widgets.tempUnit = "C"; hub.widgets.locMode = "auto"; hub.widgets.cityName = ""; hub.widgets.widgetScale = 1.0; }
        Quickshell.execDetached(["sh", "-c", "rm -f \"$HOME/.config/shell27-lock/settings.json\""]);
        desktopIcons = true; desktopTrash = false; desktopIconSize = 48;
        iconSize = 52; magnification = 1.7; magnificationEnabled = true;
        spacing = 6; margin = 6; cornerRadius = 18;
        darkMode = true; appearanceMode = "dark"; screenCornerMode = "always"; glassOpacity = 0.42; glassBlur = 21; glassLiquid = 1.48; dockStyle = "blur"; accent = "#0a84ff"; fontFamily = "Inter";
        textHighlightMode = "automatic";
        glassControlsSplit = false;
        iconTint = false; iconTintColor = "#0a84ff"; iconTintStrength = 1.0;
        hideMode = "smart"; hideDelay = 450; monitor = "";
        showTrash = true; showLabels = true; showIndicators = true; iconTile = true; iconRim = 1.0; iconEdge = 2.0; iconScale = 1.0; iconShape = "rounded"; iconCorner = 0.245; showRunningApps = true; bounceOnLaunch = true; showThumbs = true; windowCapture = true; glassLive = true;
        }

    // ── settings persistence (~/.config/macdock/settings.json) ──
    readonly property string settingsSig: [dockEnabled, settingsEnabled, desktopIcons, desktopTrash, desktopIconSize, desktopDoubleClickAction, desktopDoubleClickCommand, desktopWidgetsVisible, iconSize, magnification, magnificationEnabled, spacing, margin,
        cornerRadius, darkMode, appearanceMode, screenCornerMode, glassOpacity, glassBlur, glassLiquid, glassControlsSplit, dockStyle, wallpaperPath, String(accent), textHighlightMode, fontFamily, hideMode, hideDelay, monitor, lastPrefsPane,
        showTrash, showLabels, showIndicators, bounceOnLaunch, showThumbs, windowCapture, glassLive, iconTint, iconTintColor, iconTintStrength, iconTile, iconRim, iconEdge, iconScale, iconShape, iconCorner, showRunningApps, screenTimeEnabled].join("|")
    property bool settingsReady: false
    property string lastPrefsPane: "menubar"
    onSettingsSigChanged: if (settingsReady) saveTimer.restart()
    onShowTrashChanged: { rebuild(); if (showTrash) trashCheck(); }
    onShowThumbsChanged: rebuild()
    onWindowCaptureChanged: rebuild()

    function saveSettings() {
        var o = {
            dockEnabled: dockEnabled, settingsEnabled: settingsEnabled, desktopIcons: desktopIcons, desktopTrash: desktopTrash, desktopIconSize: desktopIconSize, desktopDoubleClickAction: desktopDoubleClickAction, desktopDoubleClickCommand: desktopDoubleClickCommand, desktopWidgetsVisible: desktopWidgetsVisible, iconSize: iconSize, magnification: magnification, magnificationEnabled: magnificationEnabled,
            spacing: spacing, margin: margin, cornerRadius: cornerRadius,
            darkMode: darkMode, appearanceMode: appearanceMode, screenCornerMode: screenCornerMode, glassOpacity: glassOpacity, dockStyle: dockStyle, wallpaperPath: wallpaperPath, glassDebug: glassDebug,
            glassRim: glassRim, glassGrain: glassGrain, glassLiquid: glassLiquid, glassBlur: glassBlur, glassControlsSplit: glassControlsSplit,
            accent: String(accent), fontFamily: fontFamily,
            textHighlightMode: textHighlightMode,
            hideMode: hideMode, hideDelay: hideDelay, monitor: monitor,
            showTrash: showTrash, showLabels: showLabels, showIndicators: showIndicators, iconTile: iconTile, iconRim: iconRim, iconEdge: iconEdge, iconScale: iconScale, iconShape: iconShape, iconCorner: iconCorner, showRunningApps: showRunningApps,
            bounceOnLaunch: bounceOnLaunch, showThumbs: showThumbs, windowCapture: windowCapture, glassLive: glassLive,
            iconTint: iconTint, iconTintColor: iconTintColor, iconTintStrength: iconTintStrength,
            screenTimeEnabled: screenTimeEnabled, lastPrefsPane: lastPrefsPane
        };
        settingsStore.setText(JSON.stringify(o, null, 2));
    }

    function applySettings(o) {
        if (!o || typeof o !== "object") return;
        var keys = ["dockEnabled", "settingsEnabled", "desktopIcons", "desktopTrash", "desktopIconSize", "desktopDoubleClickAction", "desktopDoubleClickCommand", "desktopWidgetsVisible", "iconSize", "magnification", "magnificationEnabled", "spacing", "margin", "cornerRadius",
                    "darkMode", "appearanceMode", "screenCornerMode", "glassOpacity", "dockStyle", "wallpaperPath", "glassDebug", "glassRim", "glassGrain", "glassLiquid", "glassBlur", "glassControlsSplit", "accent", "textHighlightMode", "fontFamily", "hideMode", "hideDelay", "monitor",
                    "showTrash", "showLabels", "showIndicators", "iconTile", "iconRim", "iconEdge", "iconScale", "iconShape", "iconCorner", "showRunningApps", "bounceOnLaunch", "showThumbs", "windowCapture", "glassLive", "iconTint", "iconTintColor", "iconTintStrength", "screenTimeEnabled", "lastPrefsPane"];
        for (var i = 0; i < keys.length; i++) {
            if (o[keys[i]] === undefined) continue;
            try { root[keys[i]] = o[keys[i]]; } catch (err) { }
        }
    }

    FileView {
        id: settingsStore
        path: root.configDir + "/settings.json"
        printErrors: false
        onLoaded: {
            try { root.applySettings(JSON.parse(text())); } catch (err) { }
            for (var i = 0; i < prefsWindow.panes.length; i++) {
                if (prefsWindow.panes[i].id === root.lastPrefsPane) { prefsWindow.cur = i; break; }
            }
            root.settingsReady = true;
            if (root.dockStyle === "liquid") root.startGlass();
        }
        onLoadFailed: root.settingsReady = true
    }
    Timer { id: saveTimer; interval: 400; onTriggered: root.saveSettings() }

    // shell27's own windows share the app id "org.quickshell"; use the Apple mark unless a window has a specific app identity.
    readonly property string appsIconPath: decodeURIComponent(String(Qt.resolvedUrl("../assets/apps-dock.svg")).replace(/^file:\/\//, ""))
    readonly property string logoPath: decodeURIComponent(String(Qt.resolvedUrl("../assets/apple-logo-white.svg")).replace(/^file:\/\//, ""))
    readonly property string remindersIconPath: decodeURIComponent(String(Qt.resolvedUrl("../assets/reminders-app.png")).replace(/^file:\/\//, ""))
    readonly property string airdropIconPath: decodeURIComponent(String(Qt.resolvedUrl("../assets/airdrop-app.png")).replace(/^file:\/\//, ""))
    readonly property string siriIconPath: decodeURIComponent(String(Qt.resolvedUrl("../assets/siri-app.png")).replace(/^file:\/\//, ""))
    function isShellApp(appId) { return appId === "org.quickshell"; }

    function lookup(appId) {
        if (!appId) return null;
        var e = DesktopEntries.byId(appId);
        if (!e && DesktopEntries.heuristicLookup) e = DesktopEntries.heuristicLookup(appId);
        return e;
    }

    function keyOf(appId) {
        if (appId === settingsAppKey) return settingsAppKey;
        var e = lookup(appId);
        return (e ? e.id : appId).toLowerCase();
    }

    // stable ids so a window's preview cell isn't rebuilt on every refresh
    property var winIdList: []
    property int winIdNext: 1
    function winIdFor(tl) {
        for (var i = 0; i < winIdList.length; i++) if (winIdList[i].tl === tl) return winIdList[i].id;
        var id = winIdNext++;
        winIdList.push({ tl: tl, id: id, born: Date.now() });
        return id;
    }
    function winAge(tl) {
        for (var i = 0; i < winIdList.length; i++) if (winIdList[i].tl === tl) return Date.now() - winIdList[i].born;
        return 0;
    }
    Timer { id: youngWin; interval: 250; onTriggered: root.rebuild() }

    function iconSrc(icon) {
        if (!icon) return Quickshell.iconPath("application-x-executable");
        if (icon === "reminders-app" || icon === "shell27-reminders") return "file://" + remindersIconPath;
        if (icon === "shell27-airdrop") return "file://" + airdropIconPath;
        if (icon.indexOf("file://") === 0) return icon;
        if (icon.charAt(0) === "/") return "file://" + icon;
        return Quickshell.iconPath(icon, "application-x-executable");
    }
    function iconArtScale(it) {
        if (!it) return 1;
        var icon = String(it.icon || "").toLowerCase();
        var appId = String(it.appId || it.key || "").toLowerCase();
        var name = String(it.name || "").toLowerCase();
        if (icon === siriIconPath.toLowerCase() || icon === remindersIconPath.toLowerCase()
                || icon === airdropIconPath.toLowerCase() || icon.charAt(0) === "/"
                || icon.indexOf("file://") === 0 || appId.indexOf("forkgram") >= 0 || name.indexOf("forkgram") >= 0) // yes this is a shit hack, but forkgrams icon is also just a png with a lot of empty space around it
            return 0.90;
        return 1;
    }
    // icon of a dock cell; the Trash switches to the "full" icon while there is something in it
    function cellIconSrc(it) {
        if (it && it.special === "trash" && trashFull) {
            var p = Quickshell.iconPath("user-trash-full", true);
            if (p !== "") return p;
        }
        return iconSrc(it ? it.icon : "");
    }

    // ── Trash state: the standard XDG trash (~/.local/share/Trash/files) is what Dolphin's trash:/ shows ──
    // inotifywait (inotify-tools) reports changes at once; without it the folder is checked every 3 s.
    property bool trashFull: false
    property bool trashReady: false           // first check done (it also creates the folder, which inotifywait needs)
    property bool trashPoll: false            // no inotifywait: poll instead
    readonly property string trashDir: {
        var x = Quickshell.env("XDG_DATA_HOME");
        return ((x && x !== "") ? x : Quickshell.env("HOME") + "/.local/share") + "/Trash/files";
    }
    function trashCheck() { if (!trashCheckProc.running) trashCheckProc.running = true; }
    Process {
        id: trashCheckProc
        command: ["sh", "-c", "mkdir -p \"$1\"; if [ -n \"$(ls -A \"$1\" 2>/dev/null | head -n 1)\" ]; then s=1; else s=0; fi; "
                              + "if command -v inotifywait >/dev/null 2>&1; then w=w; else w=p; fi; echo \"$s $w\"", "sh", root.trashDir]
        stdout: StdioCollector {
            onStreamFinished: {
                var t = text.trim().split(" ");
                root.trashFull = t[0] === "1";
                root.trashPoll = t[1] === "p";
                root.trashReady = true;
            }
        }
    }
    Process {
        id: trashWatch
        running: root.showTrash && root.trashReady && !root.trashPoll
        command: ["inotifywait", "-m", "-q", "-e", "create", "-e", "delete", "-e", "moved_to", "-e", "moved_from", root.trashDir]
        stdout: SplitParser { onRead: data => trashDebounce.restart() }
    }
    // Empty Trash: KDE's ktrash when it exists (it also cleans trashes on other drives and keeps Dolphin's trash icon in sync),
    // otherwise the standard XDG trash folder is cleared directly. (gio is not used: without gvfs it "succeeds" without doing anything.)
    function emptyTrash() {
        Quickshell.execDetached(["sh", "-c",
            "command -v ktrash6 >/dev/null 2>&1 && ktrash6 --empty && exit 0; "
            + "command -v ktrash5 >/dev/null 2>&1 && ktrash5 --empty && exit 0; "
            + "d=\"${XDG_DATA_HOME:-$HOME/.local/share}/Trash\"; "
            + "chmod -R u+w \"$d/files\" 2>/dev/null; "
            + "find \"$d/files\" \"$d/info\" -mindepth 1 -delete 2>/dev/null; "
            + "rm -f \"$d/directorysizes\""]);
        trashAfterEmpty.restart();
        if (bar) bar.playSound("trash", 0.8);
    }
    Timer { id: trashAfterEmpty; interval: 900; onTriggered: root.trashCheck() }
    Timer { id: trashDebounce; interval: 150; onTriggered: root.trashCheck() }
    Timer { interval: 3000; repeat: true; running: root.showTrash && root.trashPoll; onTriggered: root.trashCheck() }

    // bumped (debounced) whenever windows open, close or change focus; thumbnails re-pick their window from it
    property int windowTick: 0
    Timer { id: tickDebounce; interval: 120; onTriggered: root.windowTick++ }

    // the window an unpinned app is represented by: the focused one, else the first
    function thumbWindow(key) {
        var w = windowsFor(key);
        for (var i = 0; i < w.length; i++) if (w[i].activated) return w[i];
        return w.length > 0 ? w[0] : null;
    }

    // Give shell27 windows with distinct identities their own Dock entries.
    function appOf(tl) {
        if (tl.appId !== "org.quickshell") return tl.appId;
        if (String(tl.title || "").indexOf("Siri - ") === 0) return "siri";
        if (tl.title === "Clock") return "shell27-clock";
        if (tl.title === "Reminders") return "shell27-reminders";
        if (tl.title === "AirDrop") return "shell27-airdrop";
        if (tl.title === "System Settings") return settingsAppKey;
        if (String(tl.title || "").indexOf("Finder") >= 0) return "finder";
        return tl.appId;
    }
    function windowsFor(key) {
        var out = [];
        var tls = ToplevelManager.toplevels.values;
        for (var i = 0; i < tls.length; i++) {
            if (tls[i].appId && keyOf(appOf(tls[i])) === key) out.push(tls[i]);
        }
        return out;
    }

    // Optional genie minimize (see contrib/genie): when ~/.local/bin/shell27-genie exists, Dock clicks go through it, because
    // a window minimized with the genie sits on a hidden special workspace where Hyprland ignores activate().
    // Without the helper nothing changes.
    readonly property string genieHelper: Quickshell.env("HOME") + "/.local/bin/shell27-genie"
    FileView { id: genieProbe; path: root.genieHelper; printErrors: false }
    function genieAddr(tl) {
        var v = Hyprland.toplevels.values;
        for (var i = 0; i < v.length; i++) if (v[i].wayland === tl) return "0x" + String(v[i].address).replace(/^0x/, "");
        return "";
    }
    function genieDock(chosen, all) {
        if (!genieProbe.loaded) return false;
        var a = genieAddr(chosen);
        if (!a) return false;
        var args = [genieHelper, "dock", a];
        for (var i = 0; i < all.length; i++) { var b = genieAddr(all[i]); if (b) args.push(b); }
        Quickshell.execDetached(args);
        return true;
    }

    function launchDesktopFile(path) {
        var name = path.substring(path.lastIndexOf("/") + 1).replace(/\.desktop$/i, "");
        var launchScript = "if command -v dex >/dev/null 2>&1; then dex \"$1\" && exit 0; fi; "
            + "if command -v gtk-launch >/dev/null 2>&1; then gtk-launch \"$2\" 2>/dev/null && exit 0; fi; "
            + "exec_line=$(awk -F= '$0 == \"[Desktop Entry]\" { active=1; next } active && /^\\[/ { exit } active && $1 == \"Exec\" { sub(/^[^=]*=/, \"\"); print; exit }' \"$1\"); "
            + "terminal=$(awk -F= '$0 == \"[Desktop Entry]\" { active=1; next } active && /^\\[/ { exit } active && $1 == \"Terminal\" { print tolower($2); exit }' \"$1\"); "
            + "exec_line=$(printf '%s\\n' \"$exec_line\" | sed -E 's/%[fFuUdDnNickvm]//g; s/%%/%/g'); "
            + "[ -n \"$exec_line\" ] || exec xdg-open \"$1\"; "
            + "if [ \"$terminal\" = true ]; then for t in x-terminal-emulator kitty foot alacritty wezterm konsole xfce4-terminal xterm; do c=$(command -v \"$t\" 2>/dev/null) || continue; \"$c\" -e sh -c \"$exec_line\" && exit 0; done; fi; "
            + "exec sh -c \"$exec_line\"";
        Quickshell.execDetached(["sh", "-c", launchScript, "sh", path, name]);
    }

    function showTl(tl) { if (!tl) return; if (!(hub && hub.showToplevel && hub.showToplevel(tl))) tl.activate(); }
    function activate(item, forceNew) {
        if (item.kind === "win") { if (item.tl && !genieDock(item.tl, [item.tl])) showTl(item.tl); return; }
        if (item.path) {
            if (!item.isDir && /\.desktop$/i.test(item.path)) launchDesktopFile(item.path);
            else Quickshell.execDetached(["xdg-open", item.path]);
            return;
        }
        if (item.special === "apps") { if (bar) bar.spotOpen("apps"); return; }
        if (item.special === "settings") { root.openPrefs(); return; }
        if (item.special === "trash") {
            // the file manager first (Dolphin understands trash:/ natively); xdg-open only as the last resort
            Quickshell.execDetached(["sh", "-c",
                "if command -v dolphin >/dev/null 2>&1; then exec dolphin trash:/; fi; "
                + "for fm in nautilus thunar nemo pcmanfm-qt; do if command -v $fm >/dev/null 2>&1; then exec $fm trash:///; fi; done; "
                + "exec xdg-open trash:///"]);
            return;
        }
        var wins = windowsFor(item.key);
        if (wins.length > 0 && !forceNew) {
            var shown = [], tucked = [];
            for (var s = 0; s < wins.length; s++) ((hub && hub.isTucked && hub.isTucked(wins[s])) ? tucked : shown).push(wins[s]);
            if (shown.length === 0) { if (!genieDock(tucked[0], wins)) showTl(tucked[0]); return; }
            var idx = -1;
            for (var i = 0; i < shown.length; i++) if (shown[i].activated) idx = i;
            var chosen = shown[(idx + 1) % shown.length];
            if (!genieDock(chosen, wins)) showTl(chosen);
            return;
        }
        if (item.entry || item.key) {
            var L = {};
            for (var k in launching) L[k] = launching[k];
            L[item.key] = Date.now();
            launching = L;
            // resolve the desktop entry again at click time: the one stored in the dock model can be a stale object
            // (after the app database reloads it turned into "TypeError ... execute is not a function", and Files never opened)
            var ent = null;
            var rid = item.appId || item.key;
            try { ent = DesktopEntries.byId(rid); } catch (err) { ent = null; }
            if (!ent) { try { ent = DesktopEntries.heuristicLookup ? DesktopEntries.heuristicLookup(item.key) : null; } catch (err2) { ent = null; } }
            var ok = false;
            if (ent && typeof ent.execute === "function") { try { ent.execute(); ok = true; } catch (err3) { ok = false; } }
            if (!ok) {
                var id = rid;
                console.log("[macdock] launching", id, "via gtk-launch (desktop entry unavailable)");
                Quickshell.execDetached(["sh", "-c", 'gtk-launch "$1" 2>/dev/null || gtk-launch "$1.desktop" 2>/dev/null || exec "$1"', "sh", id]);
            }
            pruneTimer.restart();
        }
    }

    function togglePin(item) {
        var out = [], found = false;
        for (var i = 0; i < pinned.length; i++) {
            var raw = String(pinned[i]);
            var id = raw.replace(/\.desktop$/, "");
            if ((item.pathKey && raw === item.pathKey)
                    || (item.special === "settings" && id === settingsPinId)
                    || (!item.pathKey && id.toLowerCase() === item.key)) { found = true; continue; }
            out.push(pinned[i]);
        }
        if (!found && item.special === "settings") out.push(settingsPinId);
        else if (!found && item.pathKey) out.push(item.pathKey);
        else if (!found && item.entry) out.push(item.entry.id);
        pinned = out;
        store.setText(JSON.stringify(out, null, 2));
        rebuild();
    }

    function pathPinKey(path, isDir) { return (isDir ? "dir:" : "path:") + String(path); }

    function isPathPinned(path, isDir) {
        var target = pathPinKey(path, isDir);
        return pinned.some(function (value) { return String(value) === target; });
    }

    function isDesktopItemPinned(path, isDir, desktopFileName) {
        if (desktopFileName) {
            var entry = lookup(String(desktopFileName).replace(/\.desktop$/i, ""));
            if (entry) return pinned.some(function (value) {
                var id = String(value);
                return id.indexOf("dir:") !== 0 && id.indexOf("path:") !== 0
                    && id.replace(/\.desktop$/, "").toLowerCase() === entry.id.toLowerCase();
            });
        }
        return isPathPinned(path, isDir);
    }

    function toggleDesktopItemPin(path, isDir, desktopFileName) {
        if (desktopFileName) {
            var entry = lookup(String(desktopFileName).replace(/\.desktop$/i, ""));
            if (entry) { togglePin({ key: entry.id.toLowerCase(), entry: entry }); return; }
        }
        togglePathPin(path, isDir);
    }

    function togglePathPin(path, isDir) {
        var target = String(path);
        var key = pathPinKey(target, isDir);
        togglePin({ key: key, path: target, isDir: isDir === true, pathKey: key });
    }

    function reorderPinned(from, to) {
        var vis = [];
        for (var i = 0; i < items.length; i++) {
            var it = items[i];
            if (it.kind === "app" && it.pinned && (!it.special || it.special === "apps" || it.special === "settings")) vis.push(it);
            else break;
        }
        if (from < 0) return;
        if (from >= vis.length) {
            // "Apps" dragged out of its default spot (after the separators / windows) into the pinned block
            var ai = items[from];
            if (!ai || ai.special !== "apps") return;
            vis.splice(Math.max(0, Math.min(to, vis.length)), 0, ai);
        } else {
            var moved = vis.splice(from, 1)[0];
            vis.splice(Math.max(0, Math.min(to, vis.length)), 0, moved);
        }

        var out = [], have = {};
        for (var v = 0; v < vis.length; v++) {
            var pinValue = vis[v].special === "apps" ? "__apps"
                : (vis[v].special === "settings" ? settingsPinId
                : (vis[v].pathKey || (vis[v].entry ? vis[v].entry.id : "")));
            if (!pinValue) continue;
            out.push(pinValue);
            have[String(pinValue).toLowerCase()] = true;
        }
        for (var p = 0; p < pinned.length; p++) {
            var id = String(pinned[p]).replace(/\.desktop$/, "");
            if (!have[id.toLowerCase()]) out.push(pinned[p]);
        }
        pinned = out;
        store.setText(JSON.stringify(out, null, 2));
        rebuild();
    }

    function resetAppsSlot() {
        var out = [];
        for (var i = 0; i < pinned.length; i++) if (String(pinned[i]) !== "__apps") out.push(pinned[i]);
        pinned = out;
        store.setText(JSON.stringify(out, null, 2));
        rebuild();
    }

    function menuFor(item) {
        var m = [];
        if (item.kind === "win") {
            m.push({ kind: "item", label: I18n.tr("Show"), run: function () { activate(item, false); } });
            m.push({ kind: "item", label: I18n.tr("Close"), run: function () { var t = item.tl; if (!t) return; if (root.hub) root.hub.closeQuietly(function () { if (t) t.close(); }); else t.close(); } });
            m.push({ kind: "sep" });
            m.push({ kind: "item", label: I18n.tr("Settings\u2026"), run: function() { root.openPrefs(); } });
            return m;
        }
        if (item.special === "apps") {
            m.push({ kind: "item", label: I18n.tr("Open"), run: function () { activate(item, false); } });
            if (item.pinned) m.push({ kind: "item", label: I18n.tr("Reset Position"), run: function () { resetAppsSlot(); } });
            m.push({ kind: "sep" });
            m.push({ kind: "item", label: I18n.tr("Settings\u2026"), run: function() { root.openPrefs(); } });
            return m;
        }
        if (item.special === "settings") {
            m.push({ kind: "item", label: item.pinned ? I18n.tr("Remove from Dock") : I18n.tr("Keep in Dock"),
                     run: function () { togglePin(item); } });
            m.push({ kind: "item", label: I18n.tr("Open"), run: function () { activate(item, false); } });
            return m;
        }
        if (item.path) {
            m.push({ kind: "item", label: I18n.tr("Remove from Dock"), run: function () { togglePathPin(item.path, item.isDir); } });
            m.push({ kind: "item", label: I18n.tr("Open"), run: function () { activate(item, true); } });
            return m;
        }
        if (item.special === "trash") {
            m.push({ kind: "item", label: I18n.tr("Open"), run: function () { activate(item, false); } });
            m.push({ kind: "item", label: I18n.tr("Empty Trash"), confirm: true, disabled: !trashFull, run: function () { root.emptyTrash(); } });
            m.push({ kind: "sep" });
            m.push({ kind: "item", label: I18n.tr("Settings\u2026"), run: function() { root.openPrefs(); } });
            return m;
        }
        var wins = windowsFor(item.key);
        if (wins.length > 0) {
            for (var i = 0; i < wins.length && i < 8; i++) {
                (function (w) {
                    var t = w.title && w.title.length > 0 ? w.title : item.name;
                    m.push({ kind: "item", label: (w.activated ? "\u2713  " : "") + t,
                             run: function () { root.showTl(w); } });
                })(wins[i]);
            }
            m.push({ kind: "sep" });
        }
        if (item.entry) {
            m.push({ kind: "item", label: item.pinned ? I18n.tr("Remove from Dock") : I18n.tr("Keep in Dock"),
                     run: function () { togglePin(item); } });
            m.push({ kind: "item", label: wins.length > 0 ? I18n.tr("New Window") : I18n.tr("Open"),
                     run: function () { activate(item, true); } });
        }
        if (wins.length > 0) {
            m.push({ kind: "sep" });
            m.push({ kind: "item", label: I18n.tr("Quit"), run: function () {
                var ws = windowsFor(item.key);
                var closeAll = function () { for (var j = 0; j < ws.length; j++) { try { if (ws[j]) ws[j].close(); } catch (err) { } } };
                if (root.hub) root.hub.closeQuietly(closeAll); else closeAll();
            } });
        }
        
        m.push({ kind: "sep" });
        m.push({ kind: "item", label: I18n.tr("Settings\u2026"), run: function() { root.openPrefs(); } });

        return m;
    }

    property var desktopPathMeta: ({})
    property var desktopMetaQueue: []
    function requestDesktopMeta(path) {
        if (desktopPathMeta[path] !== undefined) return;
        for (var i = 0; i < desktopMetaQueue.length; i++) if (desktopMetaQueue[i] === path) return;
        desktopMetaQueue.push(path);
        if (!desktopMetaProc.running && !desktopMetaTimer.running) desktopMetaTimer.restart();
    }
    Timer {
        id: desktopMetaTimer
        interval: 20
        onTriggered: {
            if (root.desktopMetaQueue.length === 0 || desktopMetaProc.running) return;
            var p = root.desktopMetaQueue.shift();
            desktopMetaProc.pending = p;
            desktopMetaProc.command = ["awk", "-F=",
                "$0 == \"[Desktop Entry]\" { active=1; next } "
                + "active && /^\\[/ { exit } "
                + "active && $1 == \"Name\" && name == \"\" { sub(/^[^=]*=/, \"\"); gsub(/\\r$/, \"\"); name=$0 } "
                + "active && $1 == \"Icon\" && icon == \"\" { sub(/^[^=]*=/, \"\"); gsub(/\\r$/, \"\"); icon=$0 } "
                + "END { printf \"%s\\n%s\\n\", name, icon }",
                p];
            desktopMetaProc.running = true;
        }
    }
    Process {
        id: desktopMetaProc
        property string pending: ""
        stdout: StdioCollector {
            onStreamFinished: {
                var lines = text.split("\n");
                var dName = (lines[0] || "").trim();
                var dIcon = (lines[1] || "").trim();
                if (dIcon.indexOf("~/") === 0) dIcon = Quickshell.env("HOME") + dIcon.substring(1);
                var next = {};
                for (var k in root.desktopPathMeta) next[k] = root.desktopPathMeta[k];
                next[desktopMetaProc.pending] = { name: dName, icon: dIcon };
                root.desktopPathMeta = next;
                root.rebuild();
                if (root.desktopMetaQueue.length > 0) desktopMetaTimer.restart();
            }
        }
    }

    function rebuild() {
        var tls = ToplevelManager.toplevels.values;
        var running = {};
        var runOrder = [];
        for (var i = 0; i < tls.length; i++) {
            var id = appOf(tls[i]);
            if (!id) continue;
            var k = keyOf(id);
            if (!running[k]) { running[k] = true; runOrder.push({ key: k, appId: id }); }
        }

        var L = {}, now = Date.now(), changed = false;
        for (var lk in launching) {
            if (!running[lk] && now - launching[lk] < 8000) L[lk] = launching[lk];
            else changed = true;
        }
        if (changed) launching = L;

        var list = [], seen = {};
        var appsItem = { kind: "app", key: "__apps", name: I18n.tr("Apps"), icon: Quickshell.iconPath("view-app-grid", true) !== "" ? "view-app-grid" : appsIconPath,
                         entry: null, running: false, pinned: false, special: "apps" };
        var appsPlaced = false;
        for (var p = 0; p < pinned.length; p++) {
            var pinValue = String(pinned[p]);
            if (pinValue.indexOf("dir:") === 0 || pinValue.indexOf("path:") === 0) {
                var isDirPin = pinValue.indexOf("dir:") === 0;
                var pinnedPath = pinValue.substring(isDirPin ? 4 : 5);
                if (pinnedPath.charAt(0) !== "/") continue;
                var pinKey = pinValue;
                var pinnedName = pinnedPath.substring(pinnedPath.lastIndexOf("/") + 1) || pinnedPath;
                var pinnedIcon;
                if (!isDirPin && /\.desktop$/i.test(pinnedPath)) {
                    var dMeta = desktopPathMeta[pinnedPath];
                    if (dMeta === undefined) requestDesktopMeta(pinnedPath);
                    pinnedName = (dMeta && dMeta.name) ? dMeta.name : pinnedName.replace(/\.desktop$/i, "");
                    pinnedIcon = (dMeta && dMeta.icon) ? dMeta.icon : "application-x-executable";
                } else {
                    pinnedIcon = !isDirPin && /\.(png|jpe?g|webp|gif|bmp|avif|svg)$/i.test(pinnedPath)
                        ? pinnedPath : Quickshell.iconPath(isDirPin ? "folder" : "text-x-generic", true);
                }
                if (seen[pinKey]) continue;
                seen[pinKey] = true;
                list.push({ kind: "app", key: pinKey, path: pinnedPath, pathKey: pinKey, isDir: isDirPin,
                    name: pinnedName, icon: pinnedIcon, entry: null, running: false, pinned: true });
                continue;
            }
            if (pinValue === "__apps") {
                if (!appsPlaced) { appsItem.pinned = true; list.push(appsItem); appsPlaced = true; }
                continue;
            }
            if (String(pinned[p]) === settingsPinId) {
                var settingsKey = settingsAppKey.toLowerCase();
                if (!seen[settingsKey]) {
                    seen[settingsKey] = true;
                    list.push({ kind: "app", key: settingsKey, appId: settingsAppKey, name: "System Settings",
                                icon: "systemsettings", entry: null, running: !!running[settingsKey], pinned: true, special: "settings" });
                }
                continue;
            }
            var e = DesktopEntries.byId(String(pinned[p]).replace(/\.desktop$/, ""));
            if (!e) continue;
            var ek = e.id.toLowerCase();
            if (seen[ek]) continue;
            seen[ek] = true;
            list.push({ kind: "app", key: ek, appId: e.id, name: e.name, icon: ek === "shell27-airdrop" ? airdropIconPath : e.icon, entry: e,
                        running: !!running[ek], pinned: true });
        }

        var extras = [];
        for (var r = 0; r < runOrder.length; r++) if (!seen[runOrder[r].key] && root.showRunningApps) extras.push(runOrder[r]);
        if (extras.length > 0 && list.length > 0) list.push({ kind: "sep", key: "sep:run" });
        for (var x = 0; x < extras.length; x++) {
            var e2 = lookup(extras[x].appId);
            var own = isShellApp(extras[x].appId);
            var settingsApp = extras[x].appId === settingsAppKey;
            var remindersApp = extras[x].appId === "shell27-reminders";
            var airdropApp = extras[x].appId === "shell27-airdrop";
            var siriApp = extras[x].appId === "siri";
            var finderApp = extras[x].appId === "finder";
            list.push({ kind: "app", key: extras[x].key, appId: e2 ? e2.id : extras[x].appId,
                        name: settingsApp ? "System Settings" : (remindersApp ? "Reminders" : (airdropApp ? "AirDrop" : (siriApp ? "Siri" : (finderApp ? "Finder" : (own ? "shell27" : (e2 ? e2.name : extras[x].appId)))))),
                        icon: siriApp ? siriIconPath : (settingsApp ? "systemsettings" : (remindersApp ? remindersIconPath : (airdropApp ? airdropIconPath : (finderApp ? (e2 ? e2.icon : "system-file-manager") : (own ? logoPath : (e2 ? e2.icon : extras[x].appId.toLowerCase())))))),
                        entry: settingsApp ? null : e2, running: true, pinned: false, special: settingsApp ? "settings" : "" });
        }

        // window previews: one cell per open window, in their own section next to the Trash
        var winItems = [], liveWins = [];
        if (showThumbs) {
            for (var w = 0; w < tls.length; w++) {
                var tl = tls[w];
                if (!tl.appId || tl.title === "System Settings") continue;
                // live capture off: a preview cell is only an app icon, so a pinned app (its icon is already in the Dock) gets none; unpinned apps keep theirs
                if (!windowCapture && seen[keyOf(appOf(tl))]) continue;
                var e3 = lookup(appOf(tl));
                var wid = winIdFor(tl);
                liveWins.push(tl);
                if (winAge(tl) < 200) { if (!youngWin.running) youngWin.start(); continue; }     // no preview (= no capture) for brand-new windows
                var own3 = isShellApp(tl.appId) && appOf(tl) === tl.appId;
                var remindersWin = appOf(tl) === "shell27-reminders";
                var airdropWin = appOf(tl) === "shell27-airdrop";
                var siriWin = appOf(tl) === "siri";
                var finderWin = appOf(tl) === "finder";
                winItems.push({ kind: "win", key: "win:" + wid, tl: tl,
                                name: siriWin ? "Siri" : (remindersWin ? "Reminders" : (airdropWin ? "AirDrop" : (finderWin ? "Finder" : (own3 ? (tl.title || "shell27") : (e3 ? e3.name : tl.appId))))),
                                icon: siriWin ? siriIconPath : (remindersWin ? remindersIconPath : (airdropWin ? airdropIconPath : (finderWin ? (e3 ? e3.icon : "system-file-manager") : (own3 ? logoPath : (e3 ? e3.icon : tl.appId.toLowerCase()))))),
                                entry: null, running: false, pinned: false });
            }
        }
        var keep = [];
        for (var wi = 0; wi < winIdList.length; wi++) if (liveWins.indexOf(winIdList[wi].tl) >= 0) keep.push(winIdList[wi]);
        winIdList = keep;

        // [apps…] | [windows…] | Apps (Spotlight's application list) | Trash
        list.push({ kind: "sep", key: "sep:win" });
        for (var wj = 0; wj < winItems.length; wj++) list.push(winItems[wj]);
        if (winItems.length > 0) list.push({ kind: "sep", key: "sep:trash" });
        if (!appsPlaced) list.push(appsItem);
        if (showTrash) {
            list.push({ kind: "app", key: "__trash", name: "Trash", icon: "user-trash",
                        entry: null, running: false, pinned: true, special: "trash" });
        }

        var firstBuild = (lastSig === "");
        // closed apps / windows don't vanish: they stay for a moment as "leaving" cells that shrink and fade out —
        // the opening animation played backwards — then are dropped by leaveTimer's rebuild
        var liveKeys = {};
        for (var lq = 0; lq < list.length; lq++) if (list[lq].key) liveKeys[list[lq].key] = true;
        var LV = {};
        for (var lk2 in leaving) if (!liveKeys[lk2] && now - leaving[lk2] < leaveMs) LV[lk2] = leaving[lk2];
        if (!firstBuild) {
            var prev = items || [];
            for (var pv = 0; pv < prev.length; pv++) {
                var po = prev[pv];
                if (!po.key || liveKeys[po.key]) continue;
                if (LV[po.key] === undefined) { if (po.leaving) continue; LV[po.key] = now; }
                // put it back after the item that preceded it last time
                var at = 0;
                for (var pb = pv - 1; pb >= 0; pb--) {
                    var ix = -1;
                    for (var q = 0; q < list.length; q++) if (list[q].key === prev[pb].key) { ix = q; break; }
                    if (ix >= 0) { at = ix + 1; break; }
                }
                var cp = {};
                for (var f in po) cp[f] = po[f];
                cp.leaving = true; cp.leaveAt = LV[po.key]; cp.fresh = false;
                cp.tl = null;          // the window is gone: never capture a destroyed toplevel (that crashed the shell)
                list.splice(at, 0, cp);
            }
        }
        leaving = LV;
        var anyLeaving = false;
        for (var lk3 in LV) { anyLeaving = true; break; }
        if (anyLeaving) leaveTimer.restart();

        var nowKeys = {}, nA = 0, nS = 0, sig = [];
        for (var n = 0; n < list.length; n++) {
            var it = list[n];
            it.nA = nA; it.nS = nS;
            if (it.kind === "sep") nS++; else nA++;
            if (it.key && !it.leaving) {
                it.fresh = !firstBuild && !knownKeys[it.key];
                nowKeys[it.key] = true;
            }
            sig.push(it.kind + ":" + (it.key || "") + ":" + it.running + ":" + (it.icon || "") + (it.leaving ? ":L" : ""));
        }
        appCount = nA;
        sepCount = nS;
        knownKeys = nowKeys;

        var s = sig.join("|");
        if (s !== lastSig) {
            lastSig = s;
            var map = {};
            for (var mi = 0; mi < list.length; mi++) map[list[mi].key] = list[mi];
            itemMap = map;
            items = list;
            syncModel(list);
        }
    }

    // ═════════════ LIQUID GLASS BACKEND ═════════════
    // glassState: "idle" → "building" (qsb running) → "ready" | "failed". "failed" falls back to Normal Blur.
    property string glassState: "idle"
    readonly property bool liquidActive: dockStyle === "liquid" && glassState === "ready" && !(bar && bar.gaming)
    // Settings' own glass (back / forward pill, knobs of switches and sliders): available whenever the shader is built,
    // whatever the Dock style is
    readonly property bool settingsGlass: glassState === "ready" && !(bar && bar.gaming)
    // < > pill glass: glass on + this window's position on its monitor is known (also gates the hidden wallpaper capture)
    readonly property bool winGlassBg: settingsGlass && prefsGlassGeo.ok
    readonly property string glassShaderSrc: decodeURIComponent(Qt.resolvedUrl("../shaders/liquidglass.frag").toString().replace("file://", ""))
    readonly property string glassShaderOut: configDir + "/liquidglass.frag.qsb"
    readonly property url glassShaderUrl: "file://" + glassShaderOut

    onDockStyleChanged: if (dockStyle === "liquid") startGlass()
    onGlassStateChanged: console.log("[macdock-glass] state:", glassState)
    function startGlass() {
        if (dockGlassState === "idle" || dockGlassState === "failed") {
            dockGlassState = "building";
            dockQsbProc.running = true;
        }
        if (glassState === "ready" || glassState === "building") return;
        glassState = "building";
        qsbProc.running = true;
        hub.refreshWallpaper();
        refreshBusy();                 // monitor geometry for the window compositor
    }
    Process {
        id: qsbProc
        command: ["sh", "-c",
            "mkdir -p \"$(dirname \"$2\")\"; "
            + "for q in qsb qsb6 qsb-qt6 /usr/lib/qt6/bin/qsb /usr/lib64/qt6/bin/qsb /usr/lib/qt/bin/qsb; do "
            + "  if command -v \"$q\" >/dev/null 2>&1; then \"$q\" --qt6 -o \"$2\" \"$1\" && exit 0; fi; "
            + "done; "
            + "[ -f \"$1.qsb\" ] && cp \"$1.qsb\" \"$2\" && exit 0; "
            + "exit 1",
            "sh", root.glassShaderSrc, root.glassShaderOut]
        stderr: StdioCollector { onStreamFinished: if (text.trim() !== "") console.log("[macdock-glass] qsb:", text.trim()) }
        onExited: (code, status) => root.glassState = (code === 0 ? "ready" : "failed")
    }

    // The Dock has its own glass shader (dockglass.frag: Tahoe-style edge light, outer hairline, shadow, adaptive tint), built the
    // same way. It is independent of liquidglass.frag: if it fails to build or to load, the Dock keeps using the shared shader, so
    // the Control Center, menu bar and widgets are never affected.
    property string dockGlassState: "idle"        // idle → building → ready | failed
    readonly property bool dockGlassNew: dockGlassState === "ready"
    readonly property string dockGlassSrc: decodeURIComponent(Qt.resolvedUrl("../shaders/dockglass.frag").toString().replace("file://", ""))
    readonly property string dockGlassOut: configDir + "/dockglass.frag.qsb"
    readonly property url dockGlassUrl: dockGlassNew ? "file://" + dockGlassOut : glassShaderUrl
    Process {
        id: dockQsbProc
        command: ["sh", "-c",
            "mkdir -p \"$(dirname \"$2\")\"; "
            + "for q in qsb qsb6 qsb-qt6 /usr/lib/qt6/bin/qsb /usr/lib64/qt6/bin/qsb /usr/lib/qt/bin/qsb; do "
            + "  if command -v \"$q\" >/dev/null 2>&1; then \"$q\" --qt6 -o \"$2\" \"$1\" && exit 0; fi; "
            + "done; "
            + "[ -f \"$1.qsb\" ] && cp \"$1.qsb\" \"$2\" && exit 0; "
            + "exit 1",
            "sh", root.dockGlassSrc, root.dockGlassOut]
        stderr: StdioCollector { onStreamFinished: if (text.trim() !== "") console.log("[macdock-glass] dockglass qsb:", text.trim()) }
        onExited: (code, status) => root.dockGlassState = (code === 0 ? "ready" : "failed")
    }

    // wallpaper the glass refracts. Sources, in order: wallpaperPath override, Noctalia's settings.toml
    // ([wallpaper.monitors.<name>] → [wallpaper.last] → [wallpaper.default]), then awww/swww/hyprpaper.
    readonly property var wallpaperMap: hub ? hub.wallpaperMap : ({})
    Binding { target: root.hub; property: "dockWantsWallpaper"; value: root.liquidActive }
    onWallpaperMapChanged: console.log("[macdock-glass] wallpaper sources:", JSON.stringify(wallpaperMap))
    function wallpaperFor(screenName) {
        var p = wallpaperPath !== "" ? wallpaperPath
              : (wallpaperMap["wallpaper.monitors." + screenName] || wallpaperMap["wallpaper.last"]
                 || wallpaperMap["wallpaper.default"] || "");
        if (p.indexOf("~/") === 0) p = Quickshell.env("HOME") + p.substring(1);
        return p;
    }
    function fileUrl(p) {
        if (p === "") return "";
        if (p.indexOf("file://") === 0) return p;
        return "file://" + encodeURI(p).replace(/#/g, "%23").replace(/\?/g, "%3F");
    }

    // live window geometry for the backdrop compositor (polled only while Liquid Glass is on)
    readonly property var glassClients: hub ? hub.glassClients : []
    Binding { target: root.hub; property: "dockWantsGeo"; value: root.liquidActive && (root.dockEnabled || prefsWindow.visible) }
    // window captures are admitted by the shared gate in shell.qml (hub.tlFor): 0.2 s after a window appears, one every 110 ms

    // ── smart hide: which monitors have a non-floating window on their active workspace ──
    property var busyMonitors: ({})
    property var monData: []
    property bool refreshPending: false

    function refreshBusy() {
        if (monProc.running || clientProc.running) { refreshPending = true; return; }
        monProc.running = true;
    }

    // Match the 0.3.0 method: recompute directly from hyprctl's monitor/client snapshot after each compositor event.
    function computeBusy(clients) {
        if (!Array.isArray(clients)) clients = [];
        var busy = {};
        for (var m = 0; m < monData.length; m++) {
            var mon = monData[m];
            if (!mon || mon.id === undefined || !mon.name) continue;
            var ids = [mon.activeWorkspace && mon.activeWorkspace.id !== undefined ? mon.activeWorkspace.id : -999];
            if (mon.specialWorkspace && mon.specialWorkspace.id !== undefined && mon.specialWorkspace.id !== 0) ids.push(mon.specialWorkspace.id);
            for (var c = 0; c < clients.length; c++) {
                var cl = clients[c];
                if (!cl || cl.floating || !cl.mapped || cl.hidden) continue;
                if (cl.monitor !== mon.id) continue;
                if (!cl.workspace || cl.workspace.id === undefined) continue;
                if (ids.indexOf(cl.workspace.id) >= 0) { busy[mon.name] = true; break; }
            }
        }
        busyMonitors = busy;
    }

    Process {
        id: monProc
        command: ["hyprctl", "-j", "monitors"]
        stdout: StdioCollector {
            onStreamFinished: {
                try { root.monData = JSON.parse(text); } catch (err) { root.monData = []; }
                clientProc.running = true;
            }
        }
    }
    Process {
        id: clientProc
        command: ["hyprctl", "-j", "clients"]
        stdout: StdioCollector {
            onStreamFinished: {
                try { root.computeBusy(JSON.parse(text)); } catch (err) { root.computeBusy([]); }
                if (root.refreshPending) { root.refreshPending = false; monProc.running = true; }
            }
        }
    }
    Connections {
        target: Hyprland
        function onRawEvent(event) { busyDebounce.restart(); tickDebounce.restart(); }
    }
    Timer { id: busyDebounce; interval: 120; onTriggered: root.refreshBusy() }

    // The Settings window has to be floating from its FIRST frame, otherwise Hyprland tiles it full size and it only jumps to
    // floating afterwards (the float dispatches below can only run once the window is mapped). A static window rule is applied
    // at map time, so the shell registers one itself (Hyprland 0.55+ Lua, `hyprctl eval`): no Hyprland config edit needed.
    // force = false keeps it idempotent (one rule per Hyprland session); a config reload drops it, so that re-registers it.
    function registerSettingsRule(force) {
        var rule = 'hl.window_rule({ name = "system-settings-float", match = { title = "^(System Settings)$" }, float = true, center = true, border_size = 0 })';
        Quickshell.execDetached(["hyprctl", "eval", force ? ('system_settings_rule = ' + rule) : ('system_settings_rule = system_settings_rule or ' + rule)]);
    }
    Timer { id: ruleReload; interval: 400; onTriggered: root.registerSettingsRule(true) }
    Connections {
        target: Hyprland
        function onRawEvent(event) { if (event.name === "configreloaded") ruleReload.restart(); }
    }

    Component.onCompleted: {
        Quickshell.execDetached(["mkdir", "-p", configDir]);
        registerSettingsRule(false);
        rebuild();
        refreshBusy();
        trashCheck();
    }

    FileView {
        id: store
        path: root.configDir + "/pinned.json"
        printErrors: false
        onLoaded: {
            try {
                var a = JSON.parse(text());
                if (Array.isArray(a)) { root.pinned = a; root.rebuild(); }
            } catch (err) { }
        }
    }

    Connections {
        target: ToplevelManager.toplevels
        function onValuesChanged() { root.rebuild(); settle.restart(); tickDebounce.restart(); }
    }
    Connections {
        target: DesktopEntries.applications
        function onValuesChanged() { root.rebuild(); }
    }
    Timer { id: settle; interval: 350; onTriggered: root.rebuild() }
    Timer { id: pruneTimer; interval: 8200; onTriggered: root.rebuild() }

    // ───────────── UI ─────────────
    Variants {
        model: (root.settingsReady && (root.dockEnabled || root.dockClosing)) ? Quickshell.screens : []

        PanelWindow {
            id: win
            required property var modelData
            screen: modelData
            visible: !(root.hub && root.hub.startupSplashVisible)
                && (root.monitor === "" || modelData.name === root.monitor)

            anchors { left: true; right: true; bottom: true }
            implicitHeight: Math.min(modelData.height, Math.max(root.windowHeight, root.maxWindowHeight))
            color: "transparent"

            exclusionMode: ExclusionMode.Normal
            exclusiveZone: root.settledExclusiveZone

            WlrLayershell.namespace: "macdock"
            WlrLayershell.layer: WlrLayer.Top

            mask: Region { item: maskItem }

            // the lifted item lives in its own full-screen, click-through overlay so it can go anywhere on the screen
            // (the Dock's own surface only covers the bottom of the screen — it used to be cut off half way up)
            PanelWindow {
                id: tearWin
                screen: win.modelData
                visible: !(root.hub && root.hub.startupSplashVisible)
                    && (ui.tearing || tearLaunch.running || tearHome.running || ghostFade.running || oldOut.running)
                anchors { left: true; right: true; top: true; bottom: true }
                exclusionMode: ExclusionMode.Ignore
                color: "transparent"
                mask: Region {}
                WlrLayershell.namespace: "macdock-drag"
                WlrLayershell.layer: WlrLayer.Overlay
                WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
                // the window where it WAS: a still copy that takes its place the instant the real window jumps to the
                // pointer, then fades and sinks away — so the old spot never just blinks empty
                Item {
                    id: oldSnap
                    property bool shown: false
                    property var captureWant: null
                    visible: shown && opacity > 0.01
                    opacity: 0
                    transformOrigin: Item.Center
                    RectangularShadow { anchors.fill: parent; radius: 10; blur: 30; offset.y: 8; color: Qt.rgba(0, 0, 0, 0.30) }
                    Rectangle { anchors.fill: parent; radius: 10; color: Qt.rgba(0.09, 0.08, 0.09, 0.88) }
                    SafeCapture {
                        id: oldSv
                        anchors.fill: parent
                        want: oldSnap.captureWant
                        wantLive: false
                        layer.enabled: true
                        layer.effect: MultiEffect { maskEnabled: true; maskSource: oldMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                    }
                    Item { id: oldMask; anchors.fill: parent; visible: false; layer.enabled: true; Rectangle { anchors.fill: parent; radius: 10; color: "black" } }
                    ParallelAnimation {
                        id: oldOut
                        NumberAnimation { target: oldSnap; property: "opacity"; from: 1; to: 0; duration: 340; easing.type: Easing.OutCubic }
                        NumberAnimation { target: oldSnap; property: "scale"; from: 1; to: 0.94; duration: 420; easing.type: Easing.OutQuint }
                        onFinished: { oldSnap.shown = false; oldSnap.captureWant = null; }
                    }
                }
                Item {
                    id: tearGhost
                    property real zoom: 1
                    property real wob: 0
                    readonly property bool isWin: ui.tearItem !== null && ui.tearItem.kind === "win"
                    // a window preview is picked up like the window itself: the higher it's pulled out of the Dock the
                    // closer it gets to the window's real size, held near its title bar (no wiggle — it's a window)
                    readonly property real liftRaw: isWin ? Math.max(0, Math.min(1, (ui.activeTop - ui.tearY) / 240)) : 0
                    property real lift: 1 - Math.pow(1 - liftRaw, 3)
                    Behavior on lift { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }
                    readonly property real thumbW: 170
                    readonly property real liftW: thumbW + (ui.tearW - thumbW) * lift
                    readonly property real grabFy: 0.5 + (0.035 - 0.5) * lift
                    readonly property real offY: tearWin.height - win.height   // Dock surface → screen coordinates
                    visible: opacity > 0.01
                    width: isWin ? liftW : root.iconSize * 1.12
                    height: isWin ? liftW * ui.tearH / ui.tearW : width
                    x: ui.tearX - width / 2
                    y: offY + ui.tearY - height * (isWin ? grabFy : 0.5)
                    scale: zoom
                    rotation: isWin ? 0 : wob
                    Image {
                        visible: !tearGhost.isWin
                        anchors.fill: parent
                        source: ui.tearSrc
                        sourceSize: Qt.size(256, 256)
                        smooth: true; mipmap: true
                    }
                    RectangularShadow {
                        visible: tearGhost.isWin
                        anchors.fill: parent; radius: 10
                        offset.y: 6 + 14 * tearGhost.lift; blur: 18 + 32 * tearGhost.lift; spread: 0
                        color: Qt.rgba(0, 0, 0, 0.30 + 0.15 * tearGhost.lift)
                    }
                    // translucent windows (terminals) get Hyprland's blur behind them; the lifted copy can't, so it gets a
                    // dark backing instead — otherwise it reads as a faint see-through ghost, not the window
                    Rectangle {
                        visible: tearGhost.isWin
                        anchors.fill: parent; radius: 10
                        color: Qt.rgba(0.09, 0.08, 0.09, 0.88)
                    }
                    SafeCapture {
                        id: gsv
                        visible: tearGhost.isWin
                        anchors.fill: parent
                        want: (tearGhost.isWin && tearWin.visible && ui.tearItem && ui.tearItem.tl && !(root.hub && root.hub.storm)) ? ui.tearItem.tl : null
                        wantLive: tearGhost.isWin && tearWin.visible && tearGhost.visible
                        layer.enabled: true
                        layer.effect: MultiEffect { maskEnabled: true; maskSource: gsvMask; maskThresholdMin: 0.5; maskSpreadAtMin: 1.0 }
                    }
                    Item { id: gsvMask; anchors.fill: parent; visible: false; layer.enabled: true; Rectangle { anchors.fill: parent; radius: 10; color: "black" } }
                    Rectangle {
                        visible: tearGhost.isWin
                        anchors.fill: parent; radius: 10; color: "transparent"
                        border.width: 1; border.color: Qt.rgba(1, 1, 1, 0.25)
                    }
                    // light wiggle while held
                    SequentialAnimation on wob {
                        running: ui.tearing
                        loops: Animation.Infinite
                        NumberAnimation { to: 2.5; duration: 90; easing.type: Easing.InOutSine }
                        NumberAnimation { to: -2.5; duration: 180; easing.type: Easing.InOutSine }
                        NumberAnimation { to: 0; duration: 90; easing.type: Easing.InOutSine }
                    }
                }
            }

            Item {
                id: ui
                anchors.fill: parent

                // Optional genie minimize (see contrib/genie): where each app icon sits on screen (global logical px), so the
                // genie can aim at the app's own icon. ~/.cache/shell27-dock-rects.json = { "<app id, lowercase>": [x, y, w, h] }.
                // Only written when the helper is installed.
                FileView { id: genieRectsFile; path: Quickshell.env("HOME") + "/.cache/shell27-dock-rects.json"; printErrors: false }
                Timer { id: genieRectsTimer; interval: 300; onTriggered: ui.genieWriteRects() }
                Connections { target: row; function onWidthChanged() { genieRectsTimer.restart(); } function onXChanged() { genieRectsTimer.restart(); } }
                Connections { target: root; function onItemsChanged() { genieRectsTimer.restart(); } }
                Component.onCompleted: genieRectsTimer.restart()
                function genieWriteRects() {
                    if (!genieProbe.loaded) return;
                    var map = {};
                    var top = win.modelData.y + win.modelData.height - win.height;
                    for (var i = 0; i < rep.count; i++) {
                        var c = rep.itemAt(i);
                        if (!c || c.isSep || c.modelData.kind !== "app") continue;
                        var p = c.mapToItem(null, 0, 0);
                        var r = [Math.round(win.modelData.x + p.x), Math.round(top + p.y), Math.round(c.width), Math.round(c.height)];
                        if (c.modelData.key) map[String(c.modelData.key).toLowerCase()] = r;
                        if (c.modelData.appId) map[String(c.modelData.appId).toLowerCase()] = r;
                    }
                    genieRectsFile.setText(JSON.stringify(map));
                }

                // pointer x, followed EXACTLY (no animation). This used to ease over 55 ms, restarted on every pointer event: moving
                // the mouse quickly left the magnification a few frames behind the pointer, worse with many icons
                property real mx: 0
                // raw pointer x as the events arrive; ui.mx (which every cell's scale is bound to) takes it once per FRAME. A 1000 Hz mouse
                // used to re-evaluate every cell's bindings + the Row layout hundreds of times a second, more with more pinned apps.
                property real rawMx: 0
                FrameAnimation {
                    running: hh.hovered && !ui.dragging
                    onTriggered: if (ui.mx !== ui.rawMx && (!ui.menuOpen || hh.point.position.y > ui.activeTop)) ui.mx = ui.rawMx
                }
                property bool revealed: false
                property var menuItem: null
                property var menuModel: []
                property string armed: ""            // label of a confirm-type entry that was clicked once (e.g. Empty Trash)
                property real menuTailX: -1
                function updateMenuTail() {
                    if (!menuOpen) return;
                    var w = menuW;
                    var idealX = menuCx - w / 2;
                    var clampedX = Math.max(8, Math.min(ui.width - w - 8, idealX));
                    menuTailX = Math.round(menuCx - clampedX);
                }
                onMenuItemChanged: {
                    armed = "";
                    if (menuItem === null) {
                        menuCell = null;
                        menuIconTop = -1;
                        menuTailX = -1;
                    } else {
                        updateMenuTail();
                    }
                }
                // the cell the right-click menu belongs to: while the menu is open it follows that icon (its centre and its top edge), the
                // way the hover label does, as the icons magnify and the Dock widens / narrows
                property Item menuCell: null
                property real menuIconTop: -1
                function syncMenu() {
                    var c = menuCell;
                    if (!c || !c.iconImg) return;
                    var p = c.mapToItem(ui, c.width / 2, 0);
                    if (Math.abs(p.x - menuCx) > 0.05) menuCx = p.x;
                    var t = c.iconImg.mapToItem(ui, 0, 0).y;
                    if (Math.abs(t - menuIconTop) > 0.05) menuIconTop = t;
                    if (menuTailX < 0) updateMenuTail();
                }
                FrameAnimation { running: ui.menuOpen && ui.menuCell !== null; onTriggered: ui.syncMenu() }
                property real menuCx: 0
                // the menu is as wide as its longest entry (measured here whenever a menu is built)
                property real menuTextW: 0
                readonly property real menuW: Math.max(Math.round(168 * root.labelK), Math.min(Math.round(360 * root.labelK), Math.ceil(menuTextW) + Math.round(38 * root.labelK)))
                TextMetrics {
                    id: menuTm
                    font.pixelSize: Math.max(9, Math.round(13 * root.labelK))
                    font.family: root.fontForWeight(Font.Normal, root.fontFamily)
                }
                function measureMenu() {
                    var w = 0;
                    for (var i = 0; i < menuModel.length; i++) {
                        var e = menuModel[i];
                        if (e.kind === "sep") continue;
                        menuTm.text = I18n.tr(e.label);
                        w = Math.max(w, menuTm.advanceWidth);
                        if (e.confirm === true) { menuTm.text = I18n.tr("Click again to confirm"); w = Math.max(w, menuTm.advanceWidth); }
                    }
                    menuTextW = w;
                }
                onMenuModelChanged: {
                    measureMenu();
                    updateMenuTail();
                }
                readonly property bool menuOpen: menuItem !== null
                readonly property bool wantsHide: root.hideMode === "always"
                    || (root.hideMode === "smart" && root.busyMonitors[win.modelData.name] === true)
                property bool dragging: false
                property int dragIndex: -1
                property int dragTarget: -1
                property string dragKey: ""
                property bool dragTail: false          // "Apps" is being dragged out of its default spot (everything between shifts, separators included)
                property real dragPressX: 0
                property real dragDelta: 0
                property real dragShiftW: 0
                property bool justDragged: false
                // tear-off: an icon dragged up out of the Dock follows the pointer (wiggling); dropped over the desktop it
                // zooms up and fades while the app opens / comes to the front, dropped back on the Dock it flies home
                property bool tearing: false
                property var tearItem: null
                property string tearSrc: ""
                property real tearX: 0
                property real tearY: 0
                property real tearHomeX: 0
                property real tearHomeY: 0
                // window being dragged: its real size (capped) and Hyprland address
                property real tearW: 900
                property real tearH: 600
                property string tearAddr: ""
                // the real window: once its preview (pulled out of the Dock) has grown to the window's size, the real window
                // takes over under the pointer and follows it (like Super + drag) until the button is let go; a still copy
                // fades away where it used to be
                property bool following: false
                property bool oldVisible: false
                NumberAnimation { id: ghostFade; target: tearGhost; property: "opacity"; to: 0; duration: 180; easing.type: Easing.OutCubic }
                onTearXChanged: if (following) Qt.callLater(moveReal)
                onTearYChanged: {
                    if (following) Qt.callLater(moveReal);
                    else if (tearing && tearAddr && tearGhost.liftRaw >= 1) handoff();
                }
                function wsel() { return 'window = "address:' + tearAddr + '"'; }
                function realPos() {
                    return { x: Math.round(win.modelData.x + tearX - tearW / 2),
                             y: Math.round(win.modelData.y + tearGhost.offY + tearY - tearH * 0.035) };
                }
                function moveReal() {
                    if (!following || !tearAddr) return;
                    var p = realPos();
                    Hyprland.dispatch('hl.dsp.window.move({ x = ' + p.x + ', y = ' + p.y + ', "exact", ' + wsel() + ' })');
                }
                function handoff() {
                    if (following || !tearAddr) return;
                    following = true;
                    var mon = Hyprland.monitorFor(win.modelData);
                    var ws = (mon && mon.activeWorkspace) ? String(mon.activeWorkspace.name) : "";
                    var p = realPos(), sel = wsel();
                    if (ws) Hyprland.dispatch('hl.dsp.window.move({ workspace = "' + ws + '", follow = false, ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.fullscreen_state({ internal = 0, client = 0, ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.float({ action = "enable", ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.set_prop({ prop = "no_anim", value = "1", ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.resize({ x = ' + Math.round(tearW) + ', y = ' + Math.round(tearH) + ', "exact", ' + sel + ' })');
                    Hyprland.dispatch('hl.dsp.window.move({ x = ' + p.x + ', y = ' + p.y + ', "exact", ' + sel + ' })');
                    if (tearItem && tearItem.tl) tearItem.tl.activate();
                    if (oldVisible) { oldSnap.scale = 1; oldSnap.opacity = 1; oldSnap.shown = true; oldOut.restart(); }
                    // the real window appears exactly where its preview is, the preview fades off it
                    ghostFade.restart();
                }
                function finishFollow() {
                    following = false;
                    tearing = false;
                    if (tearAddr) Hyprland.dispatch('hl.dsp.window.set_prop({ prop = "no_anim", value = "0", ' + wsel() + ' })');
                    tearAddr = "";
                    if (!ghostFade.running) tearItem = null;
                    else ghostFade.finished.connect(function () { if (!ui.tearing) ui.tearItem = null; });
                }
                function hyprOf(tl) {
                    var v = Hyprland.toplevels.values;
                    for (var i = 0; i < v.length; i++) if (v[i].wayland === tl) return v[i];
                    return null;
                }
                function beginTear(item, src, homeX, homeY) {
                    if (dragging) { dragTarget = dragIndex; endDrag(); }
                    menuItem = null;
                    tearItem = item; tearSrc = src; tearHomeX = homeX; tearHomeY = homeY;
                    tearGhost.opacity = 1; tearGhost.zoom = 1;
                    following = false; ghostFade.stop();
                    tearAddr = "";
                    if (item.kind === "win") {
                        var h = hyprOf(item.tl), o = h ? h.lastIpcObject : null;
                        tearAddr = h ? ("0x" + h.address.replace(/^0x/, "")) : "";
                        var sw = win.modelData.width, sh = win.modelData.height;
                        var w = (o && o.size) ? o.size[0] : (gsv.implicitWidth || 900);
                        var hh = (o && o.size) ? o.size[1] : (gsv.implicitHeight || 600);
                        // a fullscreen / huge window comes off as a comfortable floating size, like macOS restoring it
                        var k = Math.min(1, (sw * 0.78) / w, (sh * 0.78) / hh);
                        tearW = Math.round(w * k); tearH = Math.round(hh * k);
                        // where it is now: if that's on screen here, a still copy will stand in for it at the hand-off
                        var mon0 = Hyprland.monitorFor(win.modelData);
                        oldSnap.shown = false; oldOut.stop();
                        oldVisible = !!(o && o.at && o.workspace && mon0 && mon0.activeWorkspace && o.workspace.id === mon0.activeWorkspace.id);
                        if (oldVisible) {
                            oldSnap.x = o.at[0] - win.modelData.x; oldSnap.y = o.at[1] - win.modelData.y;
                            oldSnap.width = o.size[0]; oldSnap.height = o.size[1];
                            oldSnap.captureWant = item.tl;          // one still frame (live: false)
                        }
                    }
                    tearing = true;
                }
                function endTear() {
                    if (!tearing) return;
                    // a window: let go wherever the pointer is — it simply stays there
                    if (tearAddr && (following || tearY < activeTop - 30)) {
                        if (!following) handoff();
                        finishFollow();
                        justDragged = true;
                        Qt.callLater(function () { ui.justDragged = false; });
                        return;
                    }
                    tearing = false;
                    justDragged = true;
                    Qt.callLater(function () { ui.justDragged = false; });
                    if (tearY < activeTop - 30) {
                        tearLaunch.item = tearItem;
                        tearLaunch.restart();               // enlarge + fade, then open / focus
                    } else {
                        // back on the Dock: the preview flies home and the window fades back in where it was
                        tearHome.restart();                 // back to its place
                    }
                }

                function pinnedCount() {
                    var n = 0;
                    for (var i = 0; i < root.items.length; i++) {
                        var it = root.items[i];
                        if (it.kind === "app" && it.pinned && (!it.special || it.special === "apps")) n++;
                        else break;
                    }
                    return n;
                }
                function naturalCenter(i) {
                    var c = rep.itemAt(i);
                    return c ? row.mapToItem(ui, c.x + c.width / 2, 0).x : 0;
                }
                function beginDrag(index, key, pressX, shiftW) {
                    menuItem = null;
                    dragIndex = index;
                    dragTarget = index;
                    dragKey = key;
                    dragTail = index >= pinnedCount();
                    dragPressX = pressX;
                    dragDelta = 0;
                    dragShiftW = shiftW;
                    dragging = true;
                }
                function dragUpdate(absX) {
                    dragDelta = absX - dragPressX;
                    var center = naturalCenter(dragIndex) + dragDelta;
                    var P = pinnedCount(), t = 0;
                    for (var j = 0; j < P; j++) {
                        if (j === dragIndex) continue;
                        if (naturalCenter(j) < center) t++;
                    }
                    // from its default spot "Apps" only moves once it is dropped among the pinned icons
                    if (dragTail) { dragTarget = (t >= P) ? dragIndex : t; return; }
                    dragTarget = t;
                }
                function shiftFor(i) {
                    if (dragIndex < i && i <= dragTarget) return -dragShiftW;
                    if (dragTarget <= i && i < dragIndex) return dragShiftW;
                    return 0;
                }
                function endDrag() {
                    var from = dragIndex, to = dragTarget;
                    dragging = false;
                    dragKey = "";
                    dragIndex = -1;
                    dragTarget = -1;
                    dragTail = false;
                    dragDelta = 0;
                    justDragged = true;
                    Qt.callLater(function () { ui.justDragged = false; });
                    if (to !== from) root.reorderPinned(from, to);
                }

                SequentialAnimation {
                    id: tearLaunch
                    property var item: null
                    ParallelAnimation {
                        NumberAnimation { target: tearGhost; property: "zoom"; to: tearGhost.isWin ? 2.0 : 2.6; duration: 460; easing.type: Easing.OutQuint }
                        NumberAnimation { target: tearGhost; property: "opacity"; to: 0; duration: 460; easing.type: Easing.OutCubic }
                        NumberAnimation { target: tearGhost; property: "wob"; to: 0; duration: 200 }
                    }
                    ScriptAction { script: { if (tearLaunch.item) root.activate(tearLaunch.item, false); ui.tearItem = null; } }
                }
                ParallelAnimation {
                    id: tearHome
                    NumberAnimation { target: ui; property: "tearX"; to: ui.tearHomeX; duration: 420; easing.type: Easing.OutQuint }
                    NumberAnimation { target: ui; property: "tearY"; to: ui.tearHomeY; duration: 420; easing.type: Easing.OutQuint }
                    NumberAnimation { target: tearGhost; property: "wob"; to: 0; duration: 200 }
                    onFinished: { ui.tearItem = null; ui.tearAddr = ""; }
                }

                readonly property bool tucked: wantsHide && !revealed && !menuOpen && !dragging && !tearing
                readonly property real refLeft: dock.scrolling ? (dock.x + root.hPad - dock.clampedScrollX) : (width - root.totalW0) / 2
                readonly property real activeTop: height - root.margin - root.bgHeight
                                                  - root.iconSize * (root.effMag - 1) - 12
                readonly property bool active: dragging || (hh.hovered && !tucked && (hh.point.position.y > activeTop || (menuOpen && hh.point.position.y > menu.y)))
                property real strength: active ? 1 : 0
                Behavior on strength { NumberAnimation { duration: 140; easing.type: Easing.OutCubic } }

                HoverHandler {
                    id: hh
                    onPointChanged: {
                        if (!hovered || ui.dragging) return;
                        ui.rawMx = point.position.x;
                        if (ui.strength < 0.02) ui.mx = ui.rawMx;     // coming in from outside: start under the pointer
                    }
                    onHoveredChanged: {
                        if (hovered) { hideTimer.stop(); ui.revealed = true; }
                        else hideTimer.restart();
                    }
                }
                Timer { id: hideTimer; interval: root.hideDelay; onTriggered: if (!ui.dragging) ui.revealed = false }

                // ── Liquid Glass backdrop: wallpaper + the live windows behind the Dock, in screen coordinates ──
                // Built from per-window captures (not a screen capture) so the Dock never ends up refracting itself.
                Loader {
                    id: glassBackdrop
                    active: root.liquidActive
                    // opaque wrapper: translucent windows (btop in a transparent terminal, Settings...) leave alpha < 1 in the backdrop,
                    // which made the Dock's hover label / right-click menu see-through to the REAL screen (sharp, weakly blurred).
                    // The backdrop is rendered once into the wrapper over an opaque base, so the glass always gets alpha 1.
                    sourceComponent: Item {
                        id: flatRoot
                        x: 0
                        y: -(win.modelData.height - ui.height)
                        width: win.modelData.width
                        height: win.modelData.height
                        Rectangle { x: -160; y: -160; width: parent.width + 320; height: parent.height + 320; color: "#000000" }
                        ShaderEffectSource {
                            id: flatSrc
                            anchors.fill: parent
                            sourceItem: bd
                            live: true
                            hideSource: false
                        }
                        // Edge padding: the glass blurs and refracts up to ~64 px beyond the screen edge, where the backdrop used to be empty (alpha 0),
                        // which pulled the blur toward see-through near the screen edges (e.g. popovers on the right). Mirror the edge pixels outward instead.
                        ShaderEffectSource { x: flatRoot.width; y: 0; width: 160; height: flatRoot.height; sourceItem: flatSrc; sourceRect: Qt.rect(flatRoot.width - 160, 0, 160, flatRoot.height); textureMirroring: ShaderEffectSource.MirrorHorizontally; live: true; hideSource: false }
                        ShaderEffectSource { x: -160; y: 0; width: 160; height: flatRoot.height; sourceItem: flatSrc; sourceRect: Qt.rect(0, 0, 160, flatRoot.height); textureMirroring: ShaderEffectSource.MirrorHorizontally; live: true; hideSource: false }
                        ShaderEffectSource { x: 0; y: -160; width: flatRoot.width; height: 160; sourceItem: flatSrc; sourceRect: Qt.rect(0, 0, flatRoot.width, 160); textureMirroring: ShaderEffectSource.MirrorVertically; live: true; hideSource: false }
                        ShaderEffectSource { x: 0; y: flatRoot.height; width: flatRoot.width; height: 160; sourceItem: flatSrc; sourceRect: Qt.rect(0, flatRoot.height - 160, flatRoot.width, 160); textureMirroring: ShaderEffectSource.MirrorVertically; live: true; hideSource: false }
                    Item {
                        id: bd
                        x: 0; y: 0
                        width: win.modelData.width
                        height: win.modelData.height

                        // placeholder until a wallpaper loads: deliberately colourful so a missing wallpaper is obvious
                        Rectangle {
                            anchors.fill: parent
                            gradient: Gradient {
                                orientation: Gradient.Horizontal
                                GradientStop { position: 0.0; color: "#2f6bff" }
                                GradientStop { position: 0.5; color: "#b44cff" }
                                GradientStop { position: 1.0; color: "#ff8a3d" }
                            }
                        }
                        // the wallpaper that is SHOWN only switches once the new one has finished loading, so a wallpaper change never
                        // flashes the placeholder gradient (or a black hole) through the glass
                        Image {
                            id: wpShown
                            anchors.fill: parent
                            visible: status === Image.Ready
                            fillMode: Image.PreserveAspectCrop
                            asynchronous: true
                            sourceSize.width: bd.width
                            smooth: true
                        }
                        Image {
                            id: wpNext
                            visible: false
                            width: 1; height: 1
                            onStatusChanged: {
                                console.log("[macdock-glass] wallpaper image status:", status, "(1 = ready, 2 = loading, 3 = error)", source);
                                if (status === Image.Ready) wpShown.source = source;
                            }
                            source: root.fileUrl(root.wallpaperFor(win.modelData.name))
                            fillMode: Image.PreserveAspectCrop
                            asynchronous: true
                            sourceSize.width: bd.width
                        }
                        // animated wallpaper: plays behind the Dock glass only while Real-time glass is on
                        LiveWall {
                            anchors.fill: parent
                            video: root.bar ? root.bar.glassVideo : ""
                            live: root.glassLive
                            paused: !!root.bar && (root.bar.gaming || root.bar.screenCovered[win.modelData.name] === true)
                        }

                        ListModel { id: wm }
                        Repeater {
                            id: wrep
                            model: wm
                            delegate: Item {
                                id: gw
                                property alias cap: sc
                                required property string addr
                                required property real wx
                                required property real wy
                                required property real ww
                                required property real wh
                                required property real wz
                                required property bool gone      // window closed / left this workspace: hidden at once, its capture is released shortly after
                                x: wx; y: wy; width: ww; height: wh; z: wz
                                visible: !gone                    // a window of the workspace we just left must not linger behind the Dock
                                // the capture itself is kept 300 ms after the window is gone, so a frame that is in flight can finish
                                // (destroying a capture mid-frame is what made the compositor drop the Wayland connection)
                                property bool released: false
                                onGoneChanged: { if (gone) relTimer.restart(); else { relTimer.stop(); released = false; } }
                                Timer { id: relTimer; interval: 300; onTriggered: gw.released = true }
                                // the closing window's own capture stops the moment Hyprland announces the close
                                readonly property bool closing: !!root.hub && root.hub.closingWins[String(addr).replace(/^0x/, "")] === true
                                readonly property var tl: { if (!root.hub || released || closing) return null; var t = root.hub.tlTick; return root.hub.tlFor(addr); }
                                // does this window reach the glass (Dock + the backdrop margin the refraction / blur read from)?
                                readonly property real dockTop: dock.y + bd.height - ui.height
                                readonly property bool overlap: x < dock.x + dock.width + 100 && x + width > dock.x - 100
                                    && y < dockTop + dock.height + 100 && y + height > dockTop - 100
                                // only keep capturing windows that actually reach the Dock (+ refraction margin)
                                // real-time: EVERY visible window stays captured (also while the Dock is tucked and for windows far from the Dock), so a window
                                // dragged over the Dock or a revealed Dock never starts from the bare wallpaper
                                readonly property bool nearNow: root.glassRT || (!ui.tucked
                                    && x < dock.x + dock.width + 48 && x + width > dock.x - 48
                                    && y < dockTop + dock.height + 48
                                    && y + height > dockTop - 48)
                                // a capture is only torn down 2.5 s after the window left the dock area: creating / destroying
                                // live window captures every time a window brushes past the dock is what the compositor can choke on
                                property bool near: false
                                onNearNowChanged: { if (nearNow) { nearHold.stop(); near = true; } else nearHold.restart(); }
                                Component.onCompleted: near = nearNow
                                Timer { id: nearHold; interval: 2500; onTriggered: gw.near = gw.nearNow }
                                // SafeCapture (not a Loader + bare ScreencopyView): a capture is never destroyed while a frame is in flight.
                                // `want` going null stops the stream at once but keeps the source for a moment (see SafeCapture.qml); that is
                                // what used to crash the shell when a window was closed soon after it opened.
                                GlassCapture {
                                    id: sc
                                    anchors.fill: parent
                                    placeholder: (root.bar ? root.bar.darkMode : true) ? "#1e1e20" : "#f2f2f7"
                                    glassOn: !ui.tucked
                                    want: (gw.near && !gw.released) ? gw.tl : null
                                    // Real-time glass ON: a window that reaches the Dock STREAMS (live: every frame the compositor renders), windows
                                    // elsewhere refresh at 30 Hz-ish single shots (5 Hz when far away) so they are fresh the moment they slide under the Dock.
                                    // Real-time glass OFF: the old behaviour (15 fps polling, paused while windows open / close).
                                    readonly property bool quiet: !!root.hub && (root.hub.preClose || root.hub.capturePause)
                                    readonly property bool canRun: !quiet && !ui.menuOpen && (root.glassRT
                                        ? !(root.hub && root.hub.captureQuiet) && !(root.bar && root.bar.gaming) && !gw.gone && !gw.closing
                                        : (!root.glassHold && !ui.tucked))
                                    wantLive: root.glassRT && canRun && gw.overlap && !ui.tucked
                                    Timer {
                                        interval: root.glassRT ? (gw.overlap ? 33 : 500) : 66
                                        repeat: true
                                        running: sc.canRun && !sc.wantLive && sc.armed
                                        onTriggered: sc.snap()
                                    }
                                    onHeldChanged: { if (held !== null && sc.canRun) firstShot.restart(); }
                                    Timer {
                                        id: firstShot
                                        interval: 60
                                        onTriggered: { if (sc.armed && !sc.wantLive && sc.canRun) sc.snap(); }
                                    }
                                }
                            }
                        }

                        // The layout changed (a window opened / closed / was re-tiled): Hyprland fails the running captures of the windows that moved.
                        // About 0.3 / 0.6 / 0.9 s later every capture that lost its picture is rebuilt at once and the others take a fresh frame, so the Dock
                        // glass follows the windows while they slide into place.
                        property int settleN: 0
                        // off unless SHELL27_BURST=1 is set in the environment: the extra rebuilds / frames right after a layout change are experimental
                        function burst() { if (Quickshell.env("SHELL27_BURST") !== "1") return; settleN = 0; glassSettle.restart(); }
                        function rearm() {
                            for (var q = 0; q < wrep.count; q++) {
                                var it = wrep.itemAt(q);
                                if (!it || !it.cap || it.gone || !it.cap.canRun) continue;
                                it.cap.kick();
                                if (!it.cap.wantLive) it.cap.snap();
                            }
                        }
                        Timer {
                            id: glassSettle
                            interval: 300; repeat: true
                            onTriggered: { bd.rearm(); if (++bd.settleN >= 3) stop(); }
                        }
                        function sync() {
                            var mon = null;
                            for (var i = 0; i < root.monData.length; i++)
                                if (root.monData[i].name === win.modelData.name) mon = root.monData[i];
                            if (!mon) return;
                            var ws = [mon.activeWorkspace ? mon.activeWorkspace.id : -999];
                            if (mon.specialWorkspace && mon.specialWorkspace.id !== 0) ws.push(mon.specialWorkspace.id);
                            var zoneTop = bd.height - win.height;
                            var want = {};
                            var cs = root.glassClients;
                            for (var c = 0; c < cs.length; c++) {
                                var cl = cs[c];
                                if (!cl.mapped || cl.hidden || cl.monitor !== mon.id || ws.indexOf(cl.workspace.id) < 0) continue;
                                var x = cl.at[0] - mon.x, y = cl.at[1] - mon.y, w = cl.size[0], h = cl.size[1];
                                if (x + w <= 0 || x >= bd.width || y + h <= zoneTop || y >= bd.height) continue;
                                var z = cl.floating ? 100 - Math.min(cl.focusHistoryID, 90) : 0;   // floating on top, most recently focused highest
                                want[cl.address] = { addr: cl.address, wx: x, wy: y, ww: w, wh: h, wz: z, gone: false };
                            }
                            for (var j = wm.count - 1; j >= 0; j--) {
                                var a = wm.get(j).addr;
                                if (want[a] === undefined) { if (!wm.get(j).gone) { wm.setProperty(j, "gone", true); sweep.restart(); } }
                                else { wm.set(j, want[a]); delete want[a]; }
                            }
                            for (var k in want) wm.append(want[k]);
                            bd.lastCount = wm.count;
                        }
                        Timer {
                            id: sweep
                            interval: 600
                            onTriggered: {
                                var keep = false;
                                for (var q = wm.count - 1; q >= 0; q--) {
                                    if (!wm.get(q).gone) continue;
                                    var it = wrep.itemAt(q);
                                    if (it && it.cap && it.cap.held !== null) { keep = true; continue; }
                                    wm.remove(q);
                                }
                                bd.lastCount = wm.count;
                                if (keep) sweep.restart();
                            }
                        }
                        property int lastCount: -1
                        Connections {
                            target: root
                            function onGlassClientsChanged() { bd.sync(); bd.burst(); }
                            function onMonDataChanged() { bd.sync(); }
                        }
                        Component.onCompleted: sync()
                    }
                    }
                }

                Item {
                    id: maskItem
                    // The input region only changes in 64 px steps while the Dock breathes under magnification (it used to follow dock.width
                    // exactly: a new Wayland input region every frame of every pointer move). Always a superset of the Dock.
                    readonly property real maskW: Math.min(ui.width, Math.ceil((dock.width + 8) / 64) * 64)
                    x: ui.menuOpen ? 0 : (ui.width - maskW) / 2
                    width: ui.menuOpen ? ui.width : maskW
                    y: !root.dockEnabled ? ui.height - 3 : (ui.menuOpen ? 0 : (ui.tucked ? ui.height - 3 : (hh.hovered ? ui.activeTop : dock.y)))
                    height: ui.height - y
                }

                Item {
                    id: dock
                    readonly property real maxDockW: Math.max(200, Math.min(ui.width, 1920) - 40)
                    readonly property real naturalWidth: row.width + root.hPad * 2
                    readonly property bool scrolling: naturalWidth > maxDockW
                    property real scrollX: 0
                    readonly property real maxScroll: Math.max(0, row.width - (width - root.hPad * 2))
                    readonly property real clampedScrollX: scrolling ? Math.max(0, Math.min(maxScroll, scrollX)) : 0
                    onScrollingChanged: if (!scrolling) scrollX = 0
                    onMaxScrollChanged: if (scrollX > maxScroll) scrollX = maxScroll
                    width: Math.min(naturalWidth, maxDockW)
                    height: root.bgHeight
                    anchors.horizontalCenter: parent.horizontalCenter
                          opacity: root.dockEnabled ? 1 : 0
                          Behavior on opacity { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }
                          y: ui.height - root.margin - height + (ui.tucked ? height + root.margin + 6 : 0)
                              + (root.dockEnabled ? 0 : height + root.margin + 8)
                    Behavior on y { NumberAnimation { duration: 240; easing.type: Easing.OutCubic } }

                    // ── Apple Liquid Glass: real-time refraction of the backdrop (see liquidglass.frag) ──
                    Loader {
                        id: glassLayer
                        anchors.fill: parent
                        active: root.liquidActive          // exactly as before: runs on the shared shader until dockglass.frag is built, then swaps
                        sourceComponent: Item {
                            id: dg
                            // wallpaper's dominant colour: the edge light leans toward it (slides to the new colour when the wallpaper changes)
                            property color edgeCol: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
                            Behavior on edgeCol { ColorAnimation { duration: 450; easing.type: Easing.OutCubic } }
                            // blurring at half resolution is visually identical for radii >= 8 px and costs a quarter of the GPU work
                            // the Dock gets extra blur on top of the shared Blur slider (dockBlurBoost px), so it is frosted even at the default setting
                            readonly property real eb: root.glassBlur + root.dockBlurBoost
                            readonly property real ds: eb >= 8 ? 0.5 : 1.0
                            readonly property real bn: eb * 1.5 * ds / 64.0
                            readonly property real margin: 72      // extra backdrop captured around the Dock (refraction + blur reach)
                            readonly property real padPx: root.dockGlassNew ? 30 : 10   // shader item padding (shadow room); dockglass.frag needs >= 30, the shared shader keeps its original 10

                            // Capture the actual Dock bounds in 128 px buckets instead of processing a hypothetical maximum-size region.
                            readonly property real magExtra: root.iconSize * (root.effMag - 1) * (root.magRadius / (root.iconSize + root.spacing) + 1)
                            readonly property real capInner: Math.min(Math.ceil(Math.max(dock.width, root.totalW0 + 2 * root.hPad + magExtra) / 128) * 128,
                                                                      win.modelData.width + 320 - 2 * (padPx + margin))   // the mirrored edge padding is 160 px each side
                            readonly property real capW: capInner + 2 * (padPx + margin)
                            readonly property real capH: Math.ceil((dock.height + 2 * (padPx + margin)) / 128) * 128
                            readonly property real capX: (ui.width - capW) / 2                                   // the Dock is centred in the window
                            readonly property real capY: ui.height - root.margin - dock.height + (win.modelData.height - ui.height) - padPx - margin
                            ShaderEffectSource {
                                id: bsrc
                                sourceItem: glassBackdrop.item
                                hideSource: true
                                live: !ui.tucked && !ui.menuOpen
                                visible: false
                                sourceRect: Qt.rect(dg.capX, dg.capY, dg.capW, dg.capH)
                                textureSize: Qt.size(Math.max(1, Math.round(dg.capW * dg.ds)), Math.max(1, Math.round(dg.capH * dg.ds)))
                            }
                            MultiEffect {
                                id: bblurFx
                                source: bsrc
                                width: bsrc.sourceRect.width * dg.ds; height: bsrc.sourceRect.height * dg.ds
                                blurEnabled: true
                                blurMax: 64
                                blur: Math.min(1.0, dg.bn)
                                autoPaddingEnabled: false
                                visible: false
                            }
                            // real Gaussian pre-blur of the backdrop (Qt MultiEffect): the glass shader refracts THIS texture,
                            // so there are no sampled copies of the background any more
                            ShaderEffectSource {
                                id: bblur
                                sourceItem: bblurFx
                                live: !ui.tucked && !ui.menuOpen
                                visible: false
                            }
                            MultiEffect {
                                id: bblur2Fx
                                source: bblur
                                width: bsrc.sourceRect.width * dg.ds; height: bsrc.sourceRect.height * dg.ds
                                blurEnabled: dg.bn > 1.0
                                blurMax: 64
                                blur: Math.max(0.0, Math.min(1.0, dg.bn - 1.0))
                                autoPaddingEnabled: false
                                visible: false
                            }
                            // second Gaussian pass: only active when the slider goes past a single pass's 64 px limit
                            ShaderEffectSource {
                                id: bblur2
                                // the 2nd pass is a pure copy unless the blur radius exceeds one pass: skip it then (same pixels, one GPU pass less)
                                sourceItem: dg.bn > 1.0 ? bblur2Fx : null
                                live: !ui.tucked && !ui.menuOpen
                                visible: false
                            }
                            ShaderEffect {
                                id: glassFx
                                x: -padPx; y: -padPx
                                width: dock.width + 2 * padPx
                                height: dock.height + 2 * padPx
                                fragmentShader: root.dockGlassUrl
                                onStatusChanged: {
                                    console.log("[macdock-glass] shader status:", status, "(0 = compiled, 1 = uncompiled, 2 = error)", log);
                                    if (status === ShaderEffect.Error) {
                                        // the Dock's own shader failed to load: drop back to the shared one; only if THAT fails too, give up on Liquid Glass
                                        if (root.dockGlassNew) root.dockGlassState = "failed";
                                        else root.glassState = "failed";
                                    }
                                }
                                // dockglass.frag only (ignored by liquidglass.frag): rgb = wallpaper colour, a = how strongly the edge light follows it
                                property vector4d edgeTint: Qt.vector4d(dg.edgeCol.r, dg.edgeCol.g, dg.edgeCol.b, root.dockGlassNew ? 0.5 : 0)

                                property variant src: dg.bn > 1.0 ? bblur2 : bblur
                                property real padPx: parent.padPx
                                property vector2d itemSize: Qt.vector2d(width, height)
                                property vector2d glassSize: Qt.vector2d(dock.width, dock.height)
                                property vector2d srcSize: Qt.vector2d(dg.capW, dg.capH)
                                // where this item's top-left sits inside the (fixed) capture; follows the Dock as it widens / tucks
                                property vector2d srcOffset: Qt.vector2d(dock.x - padPx - dg.capX,
                                                                         dock.y + (win.modelData.height - ui.height) - padPx - dg.capY)
                                property real pad: padPx
                                property real radius: root.cornerRadius
                                property real bezel: Math.min(dock.height * 0.36, 26)
                                property real thickness: 30 * root.glassLiquid
                                property real dispersion: 0.06 * root.glassLiquid
                                property real magnify: 0.08 * root.glassLiquid
                                property real rim: root.glassRim * 0.20
                                property real grain: root.glassGrain * 0.3     // quieter noise on the Dock glass
                                property real blurPx: 1.5            // tiny residual smoothing; the real blur is the MultiEffect pre-pass
                                property real tintMix: root.glassOpacity * 0.55
                                property real saturation: 1.25
                                property real dark: root.dockDark ? 1 : 0
                                property real debug: root.glassDebug ? 1 : 0
                                // Keep the Dock glass clean: no drop shadow.
                                property real shadowAmt: 0
                                property real rimTint: 0
                                property real ringW: 0
                            }
                        }
                    }

                    Rectangle {
                        visible: !root.liquidActive
                        anchors.fill: parent
                        radius: root.cornerRadius
                        color: root.dockDark ? Qt.rgba(0.10, 0.10, 0.11, root.glassOpacity)
                                             : Qt.rgba(1, 1, 1, root.glassOpacity * 0.55)
                        border.width: 0      // dark outer border removed

                        Rectangle {
                            anchors.fill: parent
                            anchors.margins: 0
                            radius: parent.radius - 0.35
                            color: "transparent"
                            border.width: 0.25
                            border.color: root.dockDark ? Qt.rgba(1, 1, 1, 0.06) : Qt.rgba(1, 1, 1, 0.12)
                        }
                    }

                    // same extra edge detail as the top-bar menus: faint dominant-colour edge (no dark hairline)
                    MenuBorder {
                        anchors.fill: parent      // no z: stays below the icon row, so magnified icons are drawn over the border
                        cornerR: root.cornerRadius
                        dark: root.dockDark
                        tint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
                        outline: false      // no dark hairline / shade around the dock
                    }

                    // The dark hairline of the real macOS Dock: ~1.5 px wide, centred ON the edge of the glass (half outside, half inside),
                    // about 12% dark along the straight left and right sides, easing out around the corners until it is gone where the
                    // top and bottom edges start (those carry the bright line from the glass shader instead). Plain black with alpha, so it
                    // darkens whatever is behind it and follows the wallpaper. The canvas is 3 px larger than the Dock on every side so
                    // the outer half of the line can be drawn; it only repaints when the Dock's size, corner radius or mode changes.
                    // Drawn as two small end caps (left, right = mirrored) instead of one Canvas over the whole Dock. The hairline fades out
                    // within one corner radius of each end and the Dock's HEIGHT never changes, so a cap looks the same whatever the width. The old
                    // full-width Canvas repainted (a CPU raster + texture upload) on every pointer move while the Dock widened under magnification,
                    // and the wider the Dock (more pinned apps) the slower that got. The caps are painted once (again on size / radius change).
                    Repeater {
                        model: 2
                        delegate: Canvas {
                            id: cap
                            required property int index
                            readonly property real fadeW: Math.min(root.cornerRadius, root.bgHeight / 2) * 1.05
                            anchors.top: parent.top;       anchors.topMargin: -3
                            anchors.bottom: parent.bottom; anchors.bottomMargin: -3
                            width: Math.ceil(3 + fadeW) + 3
                            antialiasing: true
                            // index 0 hugs the left edge; index 1 is the same picture mirrored on the right edge
                            x: index === 0 ? -3 : parent.width + 3 - width
                            transform: Scale { origin.x: cap.width / 2; xScale: cap.index === 0 ? 1 : -1 }
                            readonly property real strength: root.dockDark ? 0.14 : 0.12
                            onStrengthChanged: requestPaint()
                            onWidthChanged: requestPaint()
                            onHeightChanged: requestPaint()
                            Connections { target: root; function onCornerRadiusChanged() { cap.requestPaint(); } }
                            onPaint: {
                                var ctx = getContext("2d");
                                ctx.reset();
                                var m = 3, H = height;
                                var h = H - 2 * m;                         // the Dock's height
                                if (h < 4) return;
                                var r = Math.max(2, Math.min(root.cornerRadius, h / 2));
                                var fade = r * 1.05;
                                // paint as if the Dock were wide: only its near end shows inside this narrow canvas
                                var w = 2 * (fade + r) + 8;
                                var g = ctx.createLinearGradient(m, 0, m + w, 0);
                                var N = 24;
                                for (var k = 0; k <= N; k++) {
                                    var u = k / N, sm = u * u * u * (u * (u * 6 - 15) + 10), al = (strength * (1 - sm)).toFixed(4);
                                    g.addColorStop(u * fade / w, "rgba(0,0,0," + al + ")");
                                    g.addColorStop(1 - u * fade / w, "rgba(0,0,0," + al + ")");
                                }
                                ctx.strokeStyle = g;
                                ctx.lineWidth = 1.6;
                                ctx.beginPath();
                                ctx.moveTo(m + r, m);
                                ctx.lineTo(m + w - r, m);
                                ctx.arc(m + w - r, m + r, r, 1.5 * Math.PI, 2 * Math.PI, false);
                                ctx.lineTo(m + w, m + h - r);
                                ctx.arc(m + w - r, m + h - r, r, 0, 0.5 * Math.PI, false);
                                ctx.lineTo(m + r, m + h);
                                ctx.arc(m + r, m + h - r, r, 0.5 * Math.PI, Math.PI, false);
                                ctx.lineTo(m, m + r);
                                ctx.arc(m + r, m + r, r, Math.PI, 1.5 * Math.PI, false);
                                ctx.closePath();
                                ctx.stroke();
                            }
                        }
                    }

                    // Natural edge: with Liquid Glass (dockglass.frag) the edge light is drawn by the shader, so this Canvas is not even created.
                    // It stays for Normal Blur and as the fallback when the Dock's own shader is unavailable (a faint line in the wallpaper colour).
                    Loader {
                        anchors.fill: parent
                        active: !(root.liquidActive && root.dockGlassNew)
                        sourceComponent: CornerBorder {
                            anchors.fill: parent
                            cornerR: root.cornerRadius
                            dark: root.dockDark
                            tint: root.bar ? root.bar.menuBorderColor : "#8A9AB5"
                            amount: 0.12
                            lineW: 0.35
                            fade: false
                        }
                    }

                    WheelHandler {
                        enabled: dock.scrolling
                        acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
                        onWheel: event => {
                            var dx = event.pixelDelta.x !== 0 ? event.pixelDelta.x
                                   : (event.pixelDelta.y !== 0 ? event.pixelDelta.y : 0);
                            if (dx === 0) {
                                var adx = event.angleDelta.x !== 0 ? event.angleDelta.x : event.angleDelta.y;
                                dx = adx * 0.45;
                            }
                            dock.scrollX = Math.max(0, Math.min(dock.maxScroll, dock.scrollX - dx));
                            event.accepted = true;
                        }
                    }

                    MouseArea {
                        id: dockScrollMa
                        anchors.fill: parent
                        enabled: dock.scrolling
                        acceptedButtons: Qt.LeftButton
                        property real pressX: 0
                        property real startScrollX: 0
                        onPressed: mouse => {
                            pressX = mapToItem(ui, mouse.x, mouse.y).x;
                            startScrollX = dock.clampedScrollX;
                        }
                        onPositionChanged: mouse => {
                            if (!(pressedButtons & Qt.LeftButton)) return;
                            var ax = mapToItem(ui, mouse.x, mouse.y).x;
                            dock.scrollX = Math.max(0, Math.min(dock.maxScroll, startScrollX + (pressX - ax)));
                        }
                    }

                    Item {
                        id: rowViewport
                        anchors.left: parent.left; anchors.right: parent.right
                        anchors.leftMargin: root.hPad; anchors.rightMargin: root.hPad
                        anchors.top: parent.top; anchors.topMargin: -Math.ceil(root.iconSize * (root.effMag - 1) + 120)
                        anchors.bottom: parent.bottom; anchors.bottomMargin: -root.bottomPad
                        clip: dock.scrolling

                    Row {
                        id: row
                        spacing: root.spacing
                        height: root.iconSize
                        x: dock.scrolling ? -dock.clampedScrollX : Math.round((parent.width - width) / 2)
                        anchors.bottom: parent.bottom
                        anchors.bottomMargin: root.bottomPad * 2

                        Repeater {
                            id: rep
                            model: dockModel

                            delegate: Item {
                                id: cell
                                required property string key
                                required property int index
                                readonly property var modelData: root.itemMap[key] || ({ kind: "sep", key: key, nA: 0, nS: 0 })
                                readonly property bool isSep: modelData.kind === "sep"
                                readonly property bool tileEnabled: root.iconTile && modelData.special !== "trash"
                                readonly property bool canDrag: !isSep && ((modelData.pinned === true && !modelData.special) || modelData.special === "apps" || (modelData.special === "settings" && modelData.pinned === true))
                                readonly property bool torn: ui.tearing && ui.tearItem && !isSep && ui.tearItem.key === modelData.key
                                opacity: (torn ? 0.3 : (isDragged ? 0.92 : 1)) * (leavingCell ? appear : 1)
                                Behavior on opacity { NumberAnimation { duration: 220; easing.type: Easing.OutCubic } }
                                readonly property bool isDragged: ui.dragging && modelData.key === ui.dragKey

                                // app cells always show their plain icon; only window cells show a live preview
                                // (with the app's icon as a badge), grouped next to the Trash
                                readonly property var thumbWin: (!isSep && modelData.kind === "win") ? modelData.tl : null
                                // the capture only restarts when the window itself changes — refreshed Dock data hands the cell
                                // the same window again, and re-binding it used to blank the live preview for ~2 s
                                property var heldTl: null
                                readonly property string winAddr: { if (!thumbWin) return ""; var h = ui.hyprOf(thumbWin); return h ? String(h.address).replace(/^0x/, "") : ""; }
                                readonly property bool closingWin: winAddr !== "" && root.hub && root.hub.closingWins[winAddr] === true
                                onThumbWinChanged: if (thumbWin !== heldTl) heldTl = thumbWin
                                readonly property bool useThumb: thumbWin !== null
                                readonly property bool thumbReady: useThumb && (sv.hasContent === undefined || sv.hasContent === true)

                                property real dx: {
                                    if (!ui.dragging) return 0;
                                    if (isSep && !ui.dragTail) return 0;
                                    if (isDragged) return ui.dragDelta;
                                    return ui.shiftFor(index);
                                }
                                Behavior on dx {
                                    enabled: !cell.isDragged
                                    NumberAnimation { duration: 160; easing.type: Easing.OutCubic }
                                }
                                transform: Translate { x: cell.dx }
                                z: isDragged ? 100 : 0

                                readonly property Item iconImg: img
                                readonly property bool leavingCell: modelData.leaving === true
                                readonly property real artScale: root.iconArtScale(modelData)
                                readonly property real artBottomInset: root.iconSize * 0.99 * cell.s * cell.appear * (1 - cell.artScale) / 2
                                property real appear: modelData.fresh ? 0 : 1
                                Behavior on appear { NumberAnimation { duration: cell.leavingCell ? root.leaveMs : 320; easing.type: cell.leavingCell ? Easing.InOutCubic : Easing.OutCubic } }
                                Component.onCompleted: { heldTl = thumbWin; Qt.callLater(function () { cell.appear = cell.leavingCell ? 0 : 1; cell.bounceStep(); }); }
                                onLeavingCellChanged: appear = leavingCell ? 0 : 1
                                enabled: !leavingCell

                                readonly property real c0: modelData.nA * (root.iconSize + root.spacing)
                                                           + modelData.nS * (root.sepWidth + root.spacing)
                                                           + (isSep ? root.sepWidth : root.iconSize) / 2
                                readonly property real s: {
                                    if (isSep) return 1;
                                    var dist = Math.abs(ui.mx - ui.refLeft - cell.c0);
                                    var R = root.magRadius;
                                    var f = dist < R ? 0.5 * (1 + Math.cos(Math.PI * dist / R)) : 0;
                                    return 1 + (root.effMag - 1) * f * ui.strength;
                                }

                                width: isSep ? root.sepWidth * appear : root.iconSize * s * appear
                                height: root.iconSize

                                Rectangle {
                                    visible: cell.isSep
                                    width: 1
                                    height: root.iconSize * 0.85
                                    anchors.centerIn: parent
                                    color: root.dockDark ? Qt.rgba(1, 1, 1, 0.28) : Qt.rgba(0, 0, 0, 0.22)
                                }

                                Image {
                                    id: img
                                    visible: false
                                    property real lift: 0
                                    // icon art drawn at ~99%: the dock and the cells keep their size. Whole pixels only: at rest this was
                                    // 51.48 px wide and centred on a fractional x, so the GPU re-sampled the icon texture (blurry) until the
                                    // magnification made it big enough that the blur was no longer noticeable
                                    readonly property real full: Math.max(1, Math.round(root.iconSize * 0.99 * cell.s * cell.appear))
                                    width: cell.useThumb ? full : Math.max(1, Math.round(full * root.iconScale))
                                    height: width
                                    readonly property real tile: width - 2 * Math.round(width * 0.04) + 2
                                    x: Math.round((parent.width - width) / 2)
                                    anchors.bottom: parent.bottom
                                    anchors.bottomMargin: Math.round(lift) + Math.round((full - width) / 2)
                                    source: cell.isSep ? "" : root.cellIconSrc(cell.modelData)
                                    sourceSize: Qt.size(256, 256)
                                    fillMode: Image.PreserveAspectFit
                                    smooth: true
                                    mipmap: true
                                    asynchronous: String(source).indexOf("image://") !== 0
                                }
                                MultiEffect {
                                    id: iconFx
                                    visible: !cell.tileEnabled && !cell.isSep && !cell.thumbReady
                                    source: img
                                    anchors.fill: img
                                    shadowEnabled: true
                                    shadowColor: "black"
                                    shadowOpacity: 0.32
                                    shadowBlur: 0.55
                                    shadowVerticalOffset: 3
                                    // icon tint: desaturate, then colourise (no shader build needed)
                                    saturation: root.iconTint ? -0.75 * root.iconTintStrength : 0.0
                                    colorization: root.iconTint ? 1.0 * root.iconTintStrength : 0.0
                                    brightness: (ma.pressed ? -0.3 : 0.0) + (root.iconTint ? 0.14 * root.iconTintStrength : 0.0)
                                    contrast: root.iconTint ? 0.04 * root.iconTintStrength : 0.0
                                    colorizationColor: root.iconTintColor
                                }
                                IconTile {
                                    anchors.fill: img
                                    visible: cell.tileEnabled && !cell.isSep && !cell.thumbReady
                                    source: img.source.toString()
                                    active: cell.tileEnabled && !cell.isSep && !cell.thumbReady
                                    corner: root.iconCorner
                                    power: root.iconPower
                                    edge: root.iconEdge
                                    rim: root.iconRim
                                    tint: root.iconTint
                                    tintStrength: root.iconTintStrength
                                    tintColor: root.iconTintColor
                                    pressed: ma.pressed
                                }
                            // ── window thumbnail (same box as the icon, so magnification just works) ──

                                Item {
                                    id: th
                                    anchors.fill: img
                                    // kept (almost) opaque while loading so the capture isn't paused by the renderer
                                    visible: cell.useThumb
                                    opacity: cell.thumbReady ? 1 : 0.01

                                    Rectangle {      // soft drop shadow
                                        x: sv.x
                                        y: sv.y + 3
                                        width: sv.width
                                        height: sv.height
                                        radius: 5
                                        color: Qt.rgba(0, 0, 0, 0.32)
                                    }
                                    SafeCapture {
                                        id: sv
                                        anchors.centerIn: parent
                                        want: (cell.leavingCell || cell.closingWin || (root.hub && (!root.hub.windowCapture || root.hub.storm))) ? null : cell.heldTl
                                        graceMs: 250        // shorter than leaveMs (340 ms), so the capture source is released before the leaving cell is destroyed
                                        // live only while the pointer is on the Dock (where you look at them); otherwise one fresh
                                        // frame every 2 s — live previews of every window were ~8% CPU at idle
                                        wantLive: !ui.tucked && !root.previewHold && !cell.closingWin && hh.hovered
                                        Timer {
                                            interval: 2000; repeat: true; triggeredOnStart: true
                                            running: !sv.wantLive && !ui.tucked && !root.previewHold && !cell.closingWin && sv.armed
                                            onTriggered: sv.snap()
                                        }
                                        readonly property real ar: (implicitWidth > 0 && implicitHeight > 0)
                                                                   ? implicitWidth / implicitHeight : 4 / 3
                                        width: Math.min(th.width, th.height * ar)
                                        height: width / ar
                                    }
                                    Rectangle {      // thin frame + pressed dimming
                                        anchors.fill: sv
                                        radius: 3
                                        color: ma.pressed ? Qt.rgba(0, 0, 0, 0.3) : "transparent"
                                        border.width: 1
                                        border.color: root.dockDark ? Qt.rgba(1, 1, 1, 0.28) : Qt.rgba(0, 0, 0, 0.28)
                                    }
                                }
                                // small app icon in the corner, so you can tell which app the window belongs to
                                Image {
                                    id: badge
                                    visible: cell.thumbReady
                                    width: img.width * 0.46
                                    height: width
                                    x: img.x + img.width - width + 3
                                    y: img.y + img.height - height + 3
                                    source: img.source
                                    sourceSize: Qt.size(256, 256)
                                    fillMode: Image.PreserveAspectFit
                                    smooth: true
                                    mipmap: true
                                }

                                Rectangle {
                                    visible: !cell.isSep && cell.modelData.running && root.showIndicators
                                    width: 4; height: 4; radius: 2
                                    color: root.dockDark ? Qt.rgba(1, 1, 1, 0.85) : Qt.rgba(0, 0, 0, 0.6)
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    y: cell.height + 3
                                }

                                // ── launch bounce ──
                                // Bounces while the app launches. When the app opens, the bounce in progress finishes its landing, then a
                                // couple of smaller bounces settle it back onto the Dock. Nothing plays while the Dock is tucked away.
                                readonly property bool wantBounce: !cell.isSep && root.bounceOnLaunch && root.launching[cell.modelData.key] !== undefined
                                property bool bounceShown: false          // a bounce was actually visible, so it deserves a settle
                                function bounceStep() {
                                    if (ui.tucked) return;
                                    if (cell.wantBounce) { cell.bounceShown = true; if (!bounceAnim.running && !settleAnim.running) bounceAnim.start(); }
                                    else if (cell.bounceShown && !bounceAnim.running && !settleAnim.running) { cell.bounceShown = false; settleAnim.start(); }
                                }
                                onWantBounceChanged: bounceStep()
                                Connections {
                                    target: ui
                                    function onTuckedChanged() {
                                        if (ui.tucked) {                       // dock slid away: drop the bounce, it must not poke out
                                            bounceAnim.stop(); settleAnim.stop(); img.lift = 0; cell.bounceShown = false;
                                        } else cell.bounceStep();
                                    }
                                }
                                SequentialAnimation {
                                    id: bounceAnim
                                    NumberAnimation { target: img; property: "lift"; to: root.iconSize * 0.42
                                                      duration: 280; easing.type: Easing.OutCubic }
                                    NumberAnimation { target: img; property: "lift"; to: 0
                                                      duration: 280; easing.type: Easing.InCubic }
                                    onFinished: cell.bounceStep()              // goes again while still launching, otherwise settles
                                }
                                SequentialAnimation {
                                    id: settleAnim
                                    NumberAnimation { target: img; property: "lift"; to: root.iconSize * 0.16
                                                      duration: 170; easing.type: Easing.OutQuad }
                                    NumberAnimation { target: img; property: "lift"; to: 0
                                                      duration: 170; easing.type: Easing.InQuad }
                                    NumberAnimation { target: img; property: "lift"; to: root.iconSize * 0.06
                                                      duration: 120; easing.type: Easing.OutQuad }
                                    NumberAnimation { target: img; property: "lift"; to: 0
                                                      duration: 120; easing.type: Easing.InQuad }
                                    onFinished: cell.bounceStep()              // relaunched while settling: bounce again
                                }

                                // ── hover label ──
                                // macOS Tahoe style: a heavily blurred Liquid Glass bubble with a pointer tail, light / dark with the system
                                // appearance, sized from the Dock (see DockGlassPanel.qml). It is only built while it is shown.
                                // The label is a whole glass bubble (3 canvases, a masked blur capture, a shadow). It used to be built for EVERY icon the
                                // pointer crossed, so a fast sweep over many pinned apps built and tore down a bubble per icon (a hitch each): that was the
                                // "laggy when the mouse moves a bit fast, worse with many apps". It now appears once the pointer rests on an icon for a moment.
                                property bool hoverSettled: false
                                Timer { id: tipDwell; interval: 90; running: ma.containsMouse && !cell.isSep; onTriggered: cell.hoverSettled = true }
                                Connections { target: ma; function onContainsMouseChanged() { if (!ma.containsMouse) cell.hoverSettled = false; } }
                                readonly property bool tipOn: root.showLabels && !cell.isSep && cell.hoverSettled && ma.containsMouse && !ma.pressed && !ui.menuOpen && !ui.dragging
                                Loader {
                                    id: tip
                                    z: 10
                                    opacity: cell.tipOn ? 1 : 0
                                    Behavior on opacity { NumberAnimation { duration: 120 } }
                                    active: cell.tipOn || opacity > 0
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    // (no explicit width / height: the Loader takes the bubble's size from it)
                                    // the tail's tip sits just above the icon (above the magnified / bouncing icon, too)
                                    y: cell.height - img.height - img.lift - height - Math.round(9 * root.labelK)
                                    sourceComponent: DockGlassPanel {
                                        id: lp
                                        readonly property string title: cell.isSep ? "" : ((cell.modelData.kind === "win" && cell.modelData.tl && cell.modelData.tl.title) ? cell.modelData.tl.title : cell.modelData.name)
                                        // a window cell names its window and, underneath, the app it belongs to
                                        readonly property string sub: (!cell.isSep && cell.modelData.kind === "win" && cell.modelData.name && cell.modelData.name !== title) ? cell.modelData.name : ""
                                        readonly property real fs: Math.max(9, Math.round(13 * k))
                                        backdrop: glassBackdrop.item
                                        live: root.liquidActive && glassBackdrop.item !== null
                                        dark: root.darkMode
                                        k: root.labelK
                                        radius: Math.min(11.7 * k, bodyH / 2)
                                        tailW: 21 * k
                                        tailH: 5.8 * k
                                        tailTipR: 2.4 * k
                                        bodyH: sub !== "" ? 32 * k : 26 * k
                                        width: Math.ceil(Math.max(tt.width, st.visible ? st.width : 0)) + 2 * Math.round(12 * k)

                                        Text {
                                            id: tt
                                            text: lp.title
                                            width: Math.min(implicitWidth, Math.round(320 * lp.k))
                                            elide: Text.ElideRight
                                            anchors.horizontalCenter: parent.horizontalCenter
                                            anchors.verticalCenter: parent.top
                                            anchors.verticalCenterOffset: lp.sub !== "" ? 9.2 * lp.k : lp.bodyH / 2 + 0.5 * lp.k
                                            color: lp.dark ? Qt.rgba(1, 1, 1, 0.92) : Qt.rgba(0, 0, 0, 0.86)
                                            font.pixelSize: lp.fs
                                            font.family: root.fontForWeight(Font.Normal, root.fontFamily)
                                        }
                                        Text {
                                            id: st
                                            visible: lp.sub !== ""
                                            text: lp.sub
                                            width: Math.min(implicitWidth, Math.round(320 * lp.k))
                                            elide: Text.ElideRight
                                            anchors.horizontalCenter: parent.horizontalCenter
                                            anchors.verticalCenter: parent.top
                                            anchors.verticalCenterOffset: 22.4 * lp.k
                                            color: lp.dark ? Qt.rgba(1, 1, 1, 0.60) : Qt.rgba(0, 0, 0, 0.58)
                                            font.pixelSize: Math.max(8, Math.round(10.2 * lp.k))
                                            font.family: root.fontForWeight(Font.Normal, root.fontFamily)
                                        }
                                    }
                                }

                                MouseArea {
                                    id: ma
                                    visible: !cell.isSep
                                    anchors.horizontalCenter: parent.horizontalCenter
                                    anchors.bottom: parent.bottom
                                    anchors.bottomMargin: -root.bottomPad
                                    width: cell.width
                                    height: img.height + root.bottomPad
                                    hoverEnabled: true
                                    acceptedButtons: Qt.LeftButton | Qt.MiddleButton | Qt.RightButton
                                    property real pressX: 0
                                    property real pressY: 0
                                    property real scrollStart: 0
                                    property bool scrollDragging: false
                                    onPressed: mouse => {
                                        if (mouse.button === Qt.LeftButton) {
                                            var pp = ma.mapToItem(ui, mouse.x, mouse.y);
                                            pressX = pp.x; pressY = pp.y;
                                            scrollStart = dock.clampedScrollX;
                                            scrollDragging = false;
                                        }
                                    }
                                    onPositionChanged: mouse => {
                                        if (!(pressedButtons & Qt.LeftButton) || cell.isSep) return;
                                        var ap = ma.mapToItem(ui, mouse.x, mouse.y);
                                        // pulled up out of the Dock → tear the icon off (any app icon, pinned or running)
                                        if (ui.tearing) { ui.tearX = ap.x; ui.tearY = ap.y; return; }
                                        if (!scrollDragging && pressY - ap.y > 56 && (cell.modelData.kind === "app" || cell.modelData.kind === "win") && !cell.modelData.special) {
                                            var home = img.mapToItem(ui, img.width / 2, img.height / 2);
                                            ui.tearX = ap.x; ui.tearY = ap.y;
                                            ui.beginTear(cell.modelData, root.cellIconSrc(cell.modelData), home.x, home.y);
                                            return;
                                        }
                                        if (dock.scrolling) {
                                            if (!scrollDragging && Math.abs(ap.x - pressX) >= 6) scrollDragging = true;
                                            if (scrollDragging) dock.scrollX = Math.max(0, Math.min(dock.maxScroll, scrollStart + (pressX - ap.x)));
                                            return;
                                        }
                                        if (!cell.canDrag) return;
                                        var ax = ap.x;
                                        if (!ui.dragging) {
                                            if (Math.abs(ax - pressX) < 8) return;
                                            ui.beginDrag(cell.index, cell.modelData.key, pressX, cell.width + root.spacing);
                                        }
                                        if (cell.isDragged) ui.dragUpdate(ax);
                                    }
                                    onReleased: mouse => {
                                        if (scrollDragging) {
                                            scrollDragging = false;
                                            ui.justDragged = true;
                                            Qt.callLater(function () { ui.justDragged = false; });
                                            return;
                                        }
                                        if (ui.tearing) { ui.endTear(); return; }
                                        if (ui.dragging && cell.isDragged) ui.endDrag();
                                    }
                                    onCanceled: scrollDragging = false
                                    onClicked: mouse => {
                                        if (ui.justDragged) return;
                                        if (mouse.button === Qt.RightButton) {
                                            ui.menuCx = cell.mapToItem(ui, cell.width / 2, 0).x;
                                            ui.menuModel = root.menuFor(cell.modelData);
                                            ui.menuCell = cell;
                                            ui.menuItem = cell.modelData;
                                            ui.syncMenu();
                                        } else {
                                            root.activate(cell.modelData, mouse.button === Qt.MiddleButton);
                                        }
                                    }
                                }
                                
                                /*
                                DropArea {
                                    anchors.fill: parent
                                    enabled: cell.modelData.special === "trash"
                                    onEntered: drag => {
                                        if (drag.hasUrls) drag.accept(Qt.MoveAction);
                                    }
                                    onDropped: drop => {
                                        if (!drop.hasUrls || !root.hub || !root.hub.desktop) return;
                                        var desktop = root.hub.desktop;
                                        var paths = desktop.localPathsFromDrop(drop);
                                        if (paths.length === 0) return;
                                        drop.accept(Qt.MoveAction);
                                        desktop.trashMany(paths);
                                    }
                                }*/
                            }
                        }
                    }
                    }
                }

                    // frosted blurred chevron pills on dock edges (visible on hover when scrollable content extends off-screen)
                    Repeater {
                        model: 2
                        delegate: Item {
                            id: edgeHint
                            required property int index
                            readonly property bool isLeft: index === 0
                            readonly property bool activeHint: dock.scrolling && (hh.hovered || edgeMa.containsMouse)
                                && (isLeft ? dock.clampedScrollX > 1 : dock.clampedScrollX < dock.maxScroll - 1)
                            readonly property real pillR: width / 2
                            z: 25
                            visible: opacity > 0.01
                            opacity: activeHint ? (edgeMa.containsMouse ? 1.0 : 0.88) : 0
                            Behavior on opacity { NumberAnimation { duration: 150; easing.type: Easing.OutCubic } }
                            x: isLeft ? (dock.x + 6) : (dock.x + dock.width - width - 6)
                            y: dock.y + (dock.height - height) / 2
                            width: Math.max(20, Math.round(root.iconSize * 0.30))
                            height: Math.max(30, Math.round(dock.height * 0.46))
                            scale: edgeMa.containsMouse ? 1.06 : 1.0
                            Behavior on scale { NumberAnimation { duration: 120; easing.type: Easing.OutCubic } }

                            RectangularShadow {
                                anchors.fill: parent
                                radius: edgeHint.pillR
                                blur: 16
                                offset.y: 2
                                color: Qt.rgba(0, 0, 0, root.dockDark ? 0.50 : 0.30)
                            }
                            ShaderEffectSource {
                                id: edgeBlurSrc
                                sourceItem: dock
                                sourceRect: Qt.rect(edgeHint.x - dock.x, edgeHint.y - dock.y, edgeHint.width, edgeHint.height)
                                live: edgeHint.visible
                                visible: false
                            }
                            Rectangle {
                                id: edgeMask
                                anchors.fill: parent
                                radius: edgeHint.pillR
                                color: "white"
                                visible: false
                                layer.enabled: true
                            }
                            MultiEffect {
                                anchors.fill: parent
                                source: edgeBlurSrc
                                blurEnabled: true
                                blurMax: 32
                                blur: 0.75
                                autoPaddingEnabled: false
                                maskEnabled: true
                                maskSource: edgeMask
                            }
                            Rectangle {
                                anchors.fill: parent
                                radius: edgeHint.pillR
                                color: root.dockDark ? Qt.rgba(0.14, 0.14, 0.16, edgeMa.pressed ? 0.62 : 0.46)
                                                     : Qt.rgba(1, 1, 1, edgeMa.pressed ? 0.66 : 0.50)
                                border.width: 1
                                border.color: root.dockDark ? Qt.rgba(1, 1, 1, 0.24) : Qt.rgba(1, 1, 1, 0.65)
                            }
                            Canvas {
                                id: edgeArrow
                                anchors.centerIn: parent
                                width: Math.max(8, Math.round(edgeHint.width * 0.48))
                                height: Math.max(12, Math.round(width * 1.4))
                                readonly property bool dark: root.dockDark
                                onDarkChanged: requestPaint()
                                onWidthChanged: requestPaint()
                                onHeightChanged: requestPaint()
                                onPaint: {
                                    var ctx = getContext("2d");
                                    ctx.reset();
                                    ctx.strokeStyle = dark ? "rgba(255,255,255,0.92)" : "rgba(0,0,0,0.82)";
                                    ctx.lineWidth = Math.max(1.6, width * 0.18);
                                    ctx.lineCap = "round";
                                    ctx.lineJoin = "round";
                                    var p = ctx.lineWidth * 0.65;
                                    var w = width, h = height;
                                    ctx.beginPath();
                                    if (edgeHint.isLeft) {
                                        ctx.moveTo(w - p, p);
                                        ctx.lineTo(p, h / 2);
                                        ctx.lineTo(w - p, h - p);
                                    } else {
                                        ctx.moveTo(p, p);
                                        ctx.lineTo(w - p, h / 2);
                                        ctx.lineTo(p, h - p);
                                    }
                                    ctx.stroke();
                                }
                            }
                            MouseArea {
                                id: edgeMa
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: {
                                    var step = (root.iconSize + root.spacing) * 3;
                                    dock.scrollX = Math.max(0, Math.min(dock.maxScroll, dock.clampedScrollX + (edgeHint.isLeft ? -step : step)));
                                }
                            }
                        }
                    }

                MouseArea {
                    anchors.fill: parent
                    z: 50
                    visible: ui.menuOpen
                    enabled: ui.menuOpen
                    acceptedButtons: Qt.AllButtons
                    onPressed: ui.menuItem = null
                }

                // ── right-click menu ──
                // Same Tahoe Liquid Glass bubble as the hover label: blurred, light / dark, pointer tail towards the icon, scaled with the
                // Dock. Rows are 22 pt with capsule highlights, as in macOS 26.
                DockGlassPanel {
                    id: menu
                    z: 60
                    visible: opacity > 0
                    opacity: ui.menuOpen ? 1 : 0
                    scale: ui.menuOpen ? 1 : 0.96
                    transformOrigin: Item.Bottom
                    Behavior on opacity { NumberAnimation { duration: 110 } }
                    Behavior on scale { NumberAnimation { duration: 110; easing.type: Easing.OutCubic } }

                    backdrop: glassBackdrop.item
                    live: root.liquidActive && glassBackdrop.item !== null
                    frozen: ui.menuOpen      // the menu's glass stops updating while it is open
                    dark: root.darkMode
                    k: root.labelK
                    radius: 16 * k
                    tailW: 24 * k
                    tailH: 9 * k
                    tailTipR: 3.6 * k
                    readonly property real pad: Math.round(5 * k)

                    width: ui.menuW
                    bodyH: menuCol.height + 2 * pad
                    x: Math.max(8, Math.min(ui.width - width - 8, ui.menuCx - width / 2))
                    y: ui.menuIconTop >= 0 ? ui.menuIconTop - Math.round(10 * k) - height
                                           : ui.height - root.margin - root.bgHeight - root.iconSize * (root.effMag - 1) - Math.round(10 * k) - height
                    // The tail points at the icon the menu belongs to. Its position along the bubble is locked when the menu opens:
                    // re-evaluating tailX while the menu follows its icon during magnification changed shapeKey on every frame,
                    // repainting all of the bubble's canvases (blurred shadow included) on the CPU and causing severe magnification lag.
                    tailX: ui.menuTailX >= 0 ? ui.menuTailX : width / 2

                    Column {
                        id: menuCol
                        x: menu.pad
                        y: menu.pad
                        width: menu.width - 2 * menu.pad

                        Repeater {
                            model: ui.menuModel

                            delegate: Item {
                                id: mi
                                required property var modelData
                                readonly property bool isSep: modelData.kind === "sep"
                                readonly property bool off: !isSep && modelData.disabled === true
                                readonly property bool armedNow: !isSep && modelData.confirm === true && ui.armed === modelData.label
                                width: menuCol.width
                                height: isSep ? Math.round(11 * menu.k) : Math.round(22 * menu.k)

                                Rectangle {
                                    visible: mi.isSep
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: parent.width
                                    height: 1
                                    color: menu.dark ? Qt.rgba(1, 1, 1, 0.14) : Qt.rgba(0, 0, 0, 0.12)
                                }
                                Rectangle {
                                    visible: !mi.isSep && !mi.off && mia.containsMouse
                                    anchors.fill: parent
                                    radius: Math.round(8 * menu.k)          // softly rounded selection
                                    color: mi.armedNow ? "#FF453A" : root.accent
                                }
                                Text {
                                    visible: !mi.isSep
                                    x: Math.round(11 * menu.k)
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: parent.width - 2 * Math.round(11 * menu.k)
                                    elide: Text.ElideRight
                                    text: mi.isSep ? "" : (mi.armedNow ? I18n.tr("Click again to confirm") : I18n.tr(mi.modelData.label))
                                    color: (!mi.isSep && !mi.off && mia.containsMouse) ? "white"
                                         : (mi.off ? (menu.dark ? Qt.rgba(1, 1, 1, 0.30) : Qt.rgba(0, 0, 0, 0.28))
                                                   : (menu.dark ? Qt.rgba(1, 1, 1, 0.92) : Qt.rgba(0, 0, 0, 0.86)))
                                    font.pixelSize: Math.max(9, Math.round(13 * menu.k))
                                    font.family: root.fontForWeight(Font.Normal, root.fontFamily)
                                }
                                MouseArea {
                                    id: mia
                                    anchors.fill: parent
                                    enabled: !mi.isSep && !mi.off
                                    hoverEnabled: true
                                    onContainsMouseChanged: if (!containsMouse && ui.armed === mi.modelData.label) ui.armed = ""
                                    onClicked: {
                                        if (mi.modelData.confirm === true && ui.armed !== mi.modelData.label) { ui.armed = mi.modelData.label; return; }
                                        var run = mi.modelData.run;
                                        ui.menuItem = null;
                                        if (run) run();
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
