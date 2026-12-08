// Settings page: where keeper keeps its state, and the two optional buttons.
import QtQuick
import QtQuick.Controls as QQC2
import org.kde.kirigami as Kirigami
import org.kde.kcmutils as KCM

KCM.SimpleKCM {
    property alias cfg_stateDir: stateDir.text
    property alias cfg_snapshotsDir: snapshotsDir.text
    property alias cfg_pageUrl: pageUrl.text
    property alias cfg_watchMaxAgeMinutes: watchMaxAge.value
    // Plasma also passes the defaults of main.xml; unused here, declared to keep the log quiet
    property string cfg_stateDirDefault
    property string cfg_snapshotsDirDefault
    property string cfg_pageUrlDefault
    property int cfg_watchMaxAgeMinutesDefault

    Kirigami.FormLayout {
        QQC2.TextField {
            id: stateDir
            Kirigami.FormData.label: "State directory:"
            placeholderText: "/var/lib/keeper"
        }
        QQC2.Label {
            text: "The state_dir of keeper.toml."
            opacity: 0.7
        }
        QQC2.TextField {
            id: snapshotsDir
            Kirigami.FormData.label: "Snapshots folder:"
            placeholderText: "empty: no Snapshots button"
        }
        QQC2.TextField {
            id: pageUrl
            Kirigami.FormData.label: "Status page:"
            placeholderText: "empty: no Status page button"
        }
        QQC2.SpinBox {
            id: watchMaxAge
            Kirigami.FormData.label: "Watch silent after:"
            from: 5
            to: 1440
            textFromValue: (value) => value + " min"
            valueFromText: (text) => parseInt(text)
        }
        QQC2.Label {
            text: "Three times the watch's interval fits well (15 → 45 min)."
            opacity: 0.7
        }
    }
}
