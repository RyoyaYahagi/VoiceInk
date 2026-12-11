import SwiftData
import SwiftUI

// 上流の UI ファイル側への差し込みを 1〜数行に圧縮し、将来のマージ競合を抑えるため、
// フォーク固有の UI ブロックと ViewModifier をこのファイルへ集約する。

struct ForkSettingsSections: View {
    var body: some View {
        Group {
            LocalRecoverySettingsView()
            DictionaryAutomaticBackupSettings()
            Section {
                ProviderUsageView()
                EstimatedCostView()
            }
        }
    }
}

struct ForkDashboardUsageSummary: View {
    var body: some View {
        Group {
            ProviderUsageView()
            EstimatedCostView()
        }
    }
}

struct ForkHistoryDictionaryAddButton: View {
    let modelContainer: ModelContainer
    let referenceText: String

    var body: some View {
        HistoryIconButton(
            systemName: "text.badge.plus",
            help: "テキストを参照しながら辞書に修正を登録"
        ) {
            DictionaryQuickAddManager.shared.show(
                modelContainer: modelContainer,
                initialMode: .replacement,
                referenceText: referenceText
            )
        }
    }
}

struct ForkHistoryRowContextMenuModifier: ViewModifier {
    let transcription: Transcription
    let modelContainer: ModelContainer
    let onOpenDetail: () -> Void
    let onDelete: () -> Void

    func body(content: Content) -> some View {
        content.contextMenu {
            if !transcription.preferredHistoryText.isEmpty {
                Button {
                    ClipboardManager.copyToClipboard(transcription.preferredHistoryText)
                } label: {
                    Label("テキストをコピー", systemImage: "doc.on.doc")
                }
            }
            Button {
                onOpenDetail()
            } label: {
                Label("詳細を開く", systemImage: "rectangle.expand.vertical")
            }
            Divider()
            Button {
                DictionaryQuickAddManager.shared.show(
                    modelContainer: modelContainer,
                    initialMode: .replacement,
                    referenceText: transcription.preferredHistoryText
                )
            } label: {
                Label("辞書に修正を登録", systemImage: "text.badge.plus")
            }
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("削除", systemImage: "trash")
            }
        }
    }
}

extension View {
    func forkHistoryRowContextMenu(
        transcription: Transcription,
        modelContainer: ModelContainer,
        onOpenDetail: @escaping () -> Void,
        onDelete: @escaping () -> Void
    ) -> some View {
        modifier(
            ForkHistoryRowContextMenuModifier(
                transcription: transcription,
                modelContainer: modelContainer,
                onOpenDetail: onOpenDetail,
                onDelete: onDelete
            )
        )
    }
}

struct ForkCustomProviderHeader: View {
    var body: some View {
        LocalHaasSetupCard()
    }
}

extension CustomProviderManagementView {
    // Local HaaS の組み込みエントリは専用カードで管理するため、手動カスタム一覧から除外する。
    var forkEditableTranscriptionModels: [CustomCloudModel] {
        customModelManager.customModels.filter { $0.id != LocalHaasSettings.modelID }
    }
}
