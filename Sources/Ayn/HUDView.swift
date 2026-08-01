import Observation
import SwiftUI
import AynCore

@MainActor
@Observable
public final class HUDStatus {
    public enum Phase: Equatable {
        case idle
        case downloading(String, Double)
        case loading(String)
        case listening
        case error(String)
    }

    public var phase: Phase = .idle

    public init() {}

    /// True while the models are being fetched or loaded, when Listen must not
    /// be pressable.
    public var isBusy: Bool {
        switch phase {
        case .downloading, .loading: return true
        case .idle, .listening, .error: return false
        }
    }

    public var isListening: Bool { phase == .listening }

    public var label: String {
        switch phase {
        case .idle: return "Ready"
        case let .downloading(stage, fraction): return "\(stage) \(Int(fraction * 100))%"
        case let .loading(stage): return stage
        case .listening: return "Listening"
        case let .error(message): return message
        }
    }

    public var color: Color {
        switch phase {
        case .idle: return .secondary
        case .downloading, .loading: return .orange
        case .listening: return .green
        case .error: return .red
        }
    }
}

public struct HUDView: View {
    @Bindable var store: CaptionStore
    @Bindable var status: HUDStatus
    let onToggle: () -> Void

    public init(store: CaptionStore, status: HUDStatus, onToggle: @escaping () -> Void) {
        self.store = store
        self.status = status
        self.onToggle = onToggle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(status.color)
                    .frame(width: 8, height: 8)
                Text(status.label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Button(status.isListening ? "Stop" : "Listen", action: onToggle)
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .medium))
                    .disabled(status.isBusy)
            }

            if store.lines.isEmpty && !store.isSegmentInFlight {
                Text(status.isListening ? "Waiting for speech…" : "Press Listen to caption Arabic")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
            }

            ForEach(Array(store.lines.enumerated()), id: \.offset) { index, line in
                Text(line)
                    .font(.system(size: 15))
                    // Older lines recede; the newest is what you are reading.
                    .foregroundStyle(index == store.lines.count - 1 ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let preview = store.preview {
                // A guess at a sentence still being spoken is dimmed and
                // italic, because it will be rewritten when the speaker
                // finishes and styling it like a settled caption would make
                // every correction look like a bug.
                //
                // A settled caption still being written is drawn as the caption
                // it already is. It occupies this same slot and moves into
                // `lines` unchanged when the last token lands, so there is
                // nothing to see at the moment it settles.
                Text(preview)
                    .font(.system(size: 15))
                    .italic(store.isPreviewSettling ? false : true)
                    .foregroundStyle(store.isPreviewSettling ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if store.isSegmentInFlight {
                // Without this a two-second gap is indistinguishable from a
                // broken app.
                Text("…")
                    .font(.system(size: 15))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(14)
        .frame(width: 640, alignment: .leading)
    }
}
