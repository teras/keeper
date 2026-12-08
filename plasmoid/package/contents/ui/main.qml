// keeper widget: reads <state_dir>/status.json (world-readable) and the
// watch heartbeat fetched on every push; computes ages itself, so a keeper
// that stopped running shows red too. Actions only start systemd units (the
// polkit rule written by `keeper install` allows keeper@*.service); nothing
// here runs with root rights.
import QtQuick
import QtQuick.Layouts
import org.kde.plasma.plasmoid
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.components as PlasmaComponents3
import org.kde.plasma.extras as PlasmaExtras
import org.kde.plasma.plasma5support as P5Support
import org.kde.kirigami as Kirigami

PlasmoidItem {
    id: root

    // the settings (contents/config/main.xml)
    readonly property string stateDir: (Plasmoid.configuration.stateDir || "/var/lib/keeper").replace(/\/+$/, "")
    readonly property string statusFile: stateDir + "/status.json"
    readonly property string heartbeatFile: stateDir + "/watch.json"
    readonly property string snapshotsDir: Plasmoid.configuration.snapshotsDir
    readonly property string pageUrl: Plasmoid.configuration.pageUrl
    readonly property int watchMaxAge: Plasmoid.configuration.watchMaxAgeMinutes * 60   // seconds
    readonly property string separator: "---keeper-8<---"

    property var status: null
    property var heartbeat: null
    property string readError: ""
    property string actionError: ""     // stderr of a start button that failed
    property var now: new Date()

    readonly property var colors: ({ green: "#2e9e5b", yellow: "#d9a400", red: "#d64545", grey: "#9aa0a6" })

    // ------------------------------------------------------------ logic

    function parseDuration(s) {          // "1d12h", "45m", "3h" -> seconds
        let total = 0, num = ""
        const unit = { s: 1, m: 60, h: 3600, d: 86400, w: 604800 }
        for (const c of (s || "")) {
            if (c >= "0" && c <= "9") num += c
            else { total += parseInt(num || "0") * (unit[c] || 0); num = "" }
        }
        return total
    }
    function ageSeconds(iso) { return iso ? (now - new Date(iso)) / 1000 : Infinity }
    function fmtAge(sec) {
        if (!isFinite(sec)) return "never"
        if (sec < 60) return Math.floor(sec) + "s"
        if (sec < 3600) return Math.floor(sec / 60) + "m"
        if (sec < 172800) return Math.floor(sec / 3600) + "h"
        return Math.floor(sec / 86400) + "d"
    }
    function jobColor(j) {               // same rules as keeper's health.nim
        const maxAge = parseDuration(j.max_age || "1d")
        if (!j.last_ok) {   // grey while waiting for its first run
            const waiting = (j.state === "" || j.state === "running" || j.state === "interrupted") && j.created && ageSeconds(j.created) <= maxAge
            return waiting ? "grey" : "red"
        }
        if (ageSeconds(j.last_ok) > maxAge) return "red"
        if (j.state === "running") {
            if (j.running_since && ageSeconds(j.running_since) > maxAge) return "yellow"
            const last = j.last ? j.last.result : ""
            return (last === "" || last === "ok" || last === "interrupted") ? "green" : last === "warning" ? "yellow" : "red"
        }
        // interrupted: stopped by a shutdown, not failed; its age decides
        return (j.state === "ok" || j.state === "interrupted") ? "green" : j.state === "warning" ? "yellow" : "red"
    }
    function worst(a, b) {
        const order = ["grey", "green", "yellow", "red"]
        return order.indexOf(b) > order.indexOf(a) ? b : a
    }
    readonly property string watchColor: {
        if (!heartbeat) return "yellow"
        if (ageSeconds(heartbeat.generated) > watchMaxAge) return "red"
        const probs = heartbeat.problems || []     // the worst severity: crit is red, warn yellow
        return probs.some(p => p.severity === "crit") ? "red" : probs.length ? "yellow" : "green"
    }
    readonly property string watchVerdict: {
        if (!heartbeat) return "no heartbeat yet"
        // the heartbeat comes back with this host's pushes: stale means no news, not a dead watch
        const age = ageSeconds(heartbeat.generated)
        if (age > watchMaxAge) return "no news from " + heartbeat.host + " for " + fmtAge(age)
        const n = (heartbeat.problems || []).length
        return n ? n + (n === 1 ? " problem" : " problems") : "All good"
    }
    readonly property string overall: {
        if (readError || !status) return "red"
        let c = "green"
        for (const j of status.jobs) c = worst(c, jobColor(j))
        return watched ? worst(c, watchColor) : c     // any red is red, any yellow yellow
    }
    // a host that neither pushes to a watch nor is one has no heartbeat to wait for
    // (a status.json older than the "watched" field counts as watched)
    readonly property bool watched: !status || status.watched !== false
    readonly property int runningCount: status ? status.jobs.filter(j => j.state === "running").length : 0

    Plasmoid.status: overall === "red" ? PlasmaCore.Types.NeedsAttentionStatus : PlasmaCore.Types.ActiveStatus
    toolTipMainText: "keeper"
    toolTipSubText: {
        if (readError) return readError
        if (!status) return "no status yet"
        const bad = status.jobs.filter(j => ["yellow", "red"].includes(jobColor(j))).map(j => j.name + ": " + (j.state || "never"))
        let s = bad.length ? bad.join("\n") : "all jobs fine"
        if (runningCount) s += "\n" + runningCount + " running"
        if (watched) s += "\nwatch: " + watchVerdict
        return s
    }

    // ------------------------------------------------------------ data

    P5Support.DataSource {
        id: exec
        engine: "executable"
        connectedSources: []
        onNewData: (source, data) => {
            disconnectSource(source)
            if (source.indexOf(root.statusFile) < 0) {        // an action, not a refresh
                if (data["exit code"] !== 0) root.actionError = (data["stderr"] || "").trim() || source + ": exit " + data["exit code"]
                return
            }
            const parts = (data["stdout"] || "").split(root.separator)
            try { root.status = JSON.parse(parts[0]); root.readError = "" }
            catch (e) { root.status = null; root.readError = "cannot read " + root.statusFile }
            try { root.heartbeat = parts.length > 1 && parts[1].trim() ? JSON.parse(parts[1]) : null }
            catch (e) { root.heartbeat = null }
            root.now = new Date()
        }
        function run(cmd) { connectSource(cmd) }
    }
    function shellQuote(s) { return "'" + s.replace(/'/g, "'\\''") + "'" }   // the paths come from the settings
    function refresh() {
        exec.run("cat " + shellQuote(statusFile) + "; echo '" + separator + "'; cat " + shellQuote(heartbeatFile) + " 2>/dev/null; true")
    }
    function start(job) {
        actionError = ""
        exec.run("systemctl start --no-block keeper@" + job + ".service")
        refreshSoon.restart()
    }
    Timer { interval: 30000; running: true; repeat: true; triggeredOnStart: true; onTriggered: root.refresh() }
    Timer { id: refreshSoon; interval: 3000; onTriggered: root.refresh() }

    // ------------------------------------------------------------ views

    compactRepresentation: MouseArea {
        onClicked: root.expanded = !root.expanded
        Kirigami.Icon {
            anchors.fill: parent
            source: "backup"
            active: parent.containsMouse
        }
        Rectangle {
            width: Math.max(6, parent.width / 3); height: width; radius: width / 2
            anchors.right: parent.right; anchors.bottom: parent.bottom
            color: root.colors[root.overall]
            border.color: Kirigami.Theme.backgroundColor; border.width: 1
            SequentialAnimation on opacity {
                running: root.runningCount > 0; loops: Animation.Infinite
                alwaysRunToEnd: true
                NumberAnimation { to: 0.3; duration: 800 }
                NumberAnimation { to: 1.0; duration: 800 }
            }
        }
        hoverEnabled: true
    }

    fullRepresentation: ColumnLayout {
        // the widest job row, within limits: long messages wrap instead of widening the popup
        Layout.preferredWidth: Math.min(Kirigami.Units.gridUnit * 30, Math.max(Kirigami.Units.gridUnit * 20, jobs.implicitWidth))
        // never smaller than the content, whatever size Plasma remembered for the popup
        Layout.minimumWidth: Layout.preferredWidth
        Layout.maximumWidth: Layout.preferredWidth
        Layout.minimumHeight: implicitHeight
        Layout.maximumHeight: implicitHeight
        spacing: Kirigami.Units.smallSpacing

        RowLayout {
            PlasmaExtras.Heading { level: 3; text: "keeper" + (root.status ? " · " + root.status.host : "") }
            Item { Layout.fillWidth: true }
            PlasmaComponents3.ToolButton {
                icon.name: "view-refresh"; onClicked: root.refresh()
                PlasmaComponents3.ToolTip.text: "Refresh"; PlasmaComponents3.ToolTip.visible: hovered
            }
        }

        // the central watch sees every host: the verdict that matters most
        Rectangle {
            visible: root.watched
            Layout.fillWidth: true
            implicitHeight: watchBox.implicitHeight + Kirigami.Units.largeSpacing * 2
            radius: Kirigami.Units.smallSpacing
            color: "transparent"
            border.color: root.colors[root.watchColor]; border.width: 1
            RowLayout {
                id: watchBox
                anchors.fill: parent; anchors.margins: Kirigami.Units.largeSpacing
                spacing: Kirigami.Units.largeSpacing
                Rectangle {
                    Layout.alignment: Qt.AlignTop
                    Layout.topMargin: Kirigami.Units.smallSpacing
                    width: Kirigami.Units.gridUnit * 0.8; height: width; radius: width / 2
                    color: root.colors[root.watchColor]
                }
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 0
                    PlasmaExtras.Heading {
                        level: 2
                        text: root.watchVerdict
                    }
                    PlasmaComponents3.Label {
                        opacity: 0.7
                        text: root.heartbeat ? "watch on " + root.heartbeat.host + ", checked "
                                               + root.fmtAge(root.ageSeconds(root.heartbeat.generated)) + " ago"
                                               + (root.heartbeat.pending ? " · " + root.heartbeat.pending + " unconfirmed" : "")
                                             : "fetched on every push"
                    }
                    PlasmaComponents3.Label {
                        Layout.fillWidth: true
                        wrapMode: Text.WordWrap
                        visible: text !== ""
                        text: root.heartbeat ? (root.heartbeat.problems || []).map(p => "• " + p.text).join("\n") : ""
                    }
                }
            }
        }

        PlasmaExtras.Heading {
            visible: root.watched
            level: 4
            opacity: 0.7
            text: "This host"
        }

        PlasmaComponents3.Label {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            visible: text !== ""
            text: [root.readError, root.actionError].filter(e => e).join("\n")
            color: root.colors.red
        }

        ColumnLayout {
            id: jobs
            Layout.fillWidth: true
            spacing: Kirigami.Units.largeSpacing
            Repeater {
                model: root.status ? root.status.jobs : []
                delegate: RowLayout {
                    Layout.fillWidth: true
                    spacing: Kirigami.Units.smallSpacing
                    required property var modelData
                    readonly property var job: modelData
                    Rectangle {
                        width: Kirigami.Units.gridUnit * 0.6; height: width; radius: width / 2
                        color: root.colors[root.jobColor(job)]
                    }
                    ColumnLayout {
                        Layout.fillWidth: true
                        spacing: 0
                        PlasmaComponents3.Label {
                            text: job.name + (job.state === "running" ? (job.waiting_for ? "  — waiting for " + job.waiting_for + " " : "  — running ")
                                                        + root.fmtAge(root.ageSeconds(job.running_since)) : "")
                            font.bold: job.state === "running"
                            font.pointSize: Kirigami.Theme.defaultFont.pointSize * 1.15
                        }
                        PlasmaComponents3.Label {
                            Layout.fillWidth: true
                            wrapMode: Text.Wrap
                            opacity: 0.7
                            text: (job.last_ok ? "ok " + root.fmtAge(root.ageSeconds(job.last_ok)) + " ago" : "never ok") + " · max " + job.max_age +
                                  (job.last && job.last.message ? " · " + job.last.message : "")
                        }
                    }
                    PlasmaComponents3.ToolButton {
                        icon.name: "media-playback-start"
                        enabled: job.state !== "running"
                        onClicked: root.start(job.name)
                        PlasmaComponents3.ToolTip.text: "Run " + job.name + " now"
                        PlasmaComponents3.ToolTip.visible: hovered
                    }
                }
            }
        }

        Kirigami.Separator { Layout.fillWidth: true; visible: buttons.visible }

        RowLayout {
            id: buttons
            visible: root.snapshotsDir !== "" || root.pageUrl !== ""
            PlasmaComponents3.Button {
                visible: root.snapshotsDir !== ""
                icon.name: "folder-open"; text: "Snapshots"
                onClicked: Qt.openUrlExternally("file://" + root.snapshotsDir)
            }
            PlasmaComponents3.Button {
                visible: root.pageUrl !== ""
                icon.name: "internet-web-browser"; text: "Status page"
                onClicked: Qt.openUrlExternally(root.pageUrl)
            }
            Item { Layout.fillWidth: true }
        }
    }
}
