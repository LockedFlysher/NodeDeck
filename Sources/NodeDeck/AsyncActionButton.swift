import SwiftUI

/// Reusable button with immediate pressed/loading feedback and automatic double-click prevention.
struct AsyncActionButton<Label: View>: View {
    enum Variant {
        case prominent
        case bordered
        case destructiveProminent
        case destructiveBordered
    }

    let variant: Variant
    let controlSize: ControlSize
    let disabled: Bool
    let action: () async -> Void
    @ViewBuilder let label: () -> Label

    @State private var isRunning = false

    init(
        variant: Variant = .bordered,
        controlSize: ControlSize = .regular,
        disabled: Bool = false,
        action: @escaping () async -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.variant = variant
        self.controlSize = controlSize
        self.disabled = disabled
        self.action = action
        self.label = label
    }

    var body: some View {
        let btn = Button(role: (variant == .destructiveProminent || variant == .destructiveBordered) ? .destructive : nil) {
            guard !isRunning else { return }
            isRunning = true
            Task { @MainActor in
                defer { isRunning = false }
                await action()
            }
        } label: {
            HStack(spacing: 6) {
                if isRunning {
                    ProgressView()
                        .controlSize(.mini)
                }
                label()
            }
            .lineLimit(1)
        }
        .controlSize(controlSize)
        .disabled(disabled || isRunning)
        .opacity(isRunning ? 0.8 : 1.0)

        switch variant {
        case .prominent:
            btn.buttonStyle(.borderedProminent).tint(AppTheme.accent)
        case .destructiveProminent:
            btn.buttonStyle(.borderedProminent).tint(.red)
        case .bordered, .destructiveBordered:
            btn.buttonStyle(.bordered)
        }
    }
}

/// Immediate tactile loading wrapper for synchronous trigger actions that kick off background work
/// (e.g., launching stream / opening file transfer with an initial ping).
struct BriefBusyButton<Label: View>: View {
    let prominent: Bool
    let busyDurationMs: UInt64
    let disabled: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isBusy = false

    init(
        prominent: Bool = false,
        busyDurationMs: UInt64 = 700,
        disabled: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.prominent = prominent
        self.busyDurationMs = busyDurationMs
        self.disabled = disabled
        self.action = action
        self.label = label
    }

    var body: some View {
        let btn = Button {
            guard !isBusy else { return }
            isBusy = true
            action()
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: busyDurationMs * 1_000_000)
                isBusy = false
            }
        } label: {
            HStack(spacing: 6) {
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
                label()
            }
            .lineLimit(1)
        }
        .disabled(disabled || isBusy)
        .opacity(isBusy ? 0.82 : 1.0)

        if prominent {
            btn.buttonStyle(.borderedProminent).tint(AppTheme.accent)
        } else {
            btn.buttonStyle(.bordered)
        }
    }
}
