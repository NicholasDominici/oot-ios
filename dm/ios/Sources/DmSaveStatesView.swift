// Minimal floating Save States strip over the live game (iOS, iPadOS & iPhone Duo).
// Floats along the bottom of the screen so the live game remains unobstructed above it:
// tap a screenshot to resume, tap + to save, press and hold a screenshot to overwrite or delete,
// or tap the game above to dismiss.
import SwiftUI
import UIKit

private struct SaveSlotModel: Identifiable, Equatable {
    let id: Int
    let occupied: Bool
    let liveSession: Bool
    let timestampUnix: UInt64
    let thumbPath: String

    init(from c: dm_ss_slot_info_t) {
        self.id = Int(c.slot)
        self.occupied = c.occupied != 0
        self.liveSession = c.live_session != 0
        self.timestampUnix = c.timestamp_unix
        self.thumbPath = withUnsafePointer(to: c.thumb_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: c.thumb_path)) {
                String(cString: $0)
            }
        }
    }

    var relativeTime: String {
        guard timestampUnix > 0 else { return "" }
        let dt = max(0, Date().timeIntervalSince1970 - Double(timestampUnix))
        if dt < 10 { return "Just now" }
        if dt < 60 { return "\(Int(dt))s ago" }
        if dt < 3600 { return "\(Int(dt / 60))m ago" }
        if dt < 86400 { return "\(Int(dt / 3600))h ago" }
        let days = Int(dt / 86400)
        return days == 1 ? "1d ago" : "\(days)d ago"
    }
}

private final class SaveStatesStore: ObservableObject {
    @Published var slots: [SaveSlotModel] = []
    @Published var busySlot: Int? = nil
    @Published var statusBanner: String? = nil
    @Published var statusError: Bool = false

    func reload() {
        var raw = Array(repeating: dm_ss_slot_info_t(), count: Int(DM_SS_MAX_SLOTS) + 1)
        let n = Int(dm_ss_list_slots(&raw, Int32(raw.count)))
        let all = (0..<n).map { SaveSlotModel(from: raw[$0]) }
        self.slots = all.filter { $0.id >= 1 }
    }

    func save(slot: Int) {
        guard busySlot == nil else { return }
        busySlot = slot
        statusBanner = "Saving…"
        statusError = false
        let box = CallbackBox { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busySlot = nil
                self.statusBanner = ok ? nil : msg
                self.statusError = !ok
                self.reload()
                UINotificationFeedbackGenerator().notificationOccurred(ok ? .success : .error)
            }
        }
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let queued = dm_ss_request_save(Int32(slot), dmSaveStateBridgeCB, ptr)
        if queued == 0 {
            Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            busySlot = nil
            statusBanner = "Save already in progress"
            statusError = true
        }
    }

    func load(slot: Int, dismiss: @escaping () -> Void) {
        guard busySlot == nil else { return }
        busySlot = slot
        statusBanner = nil
        statusError = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let box = CallbackBox { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busySlot = nil
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                } else {
                    self.statusBanner = msg
                    self.statusError = true
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let queued = dm_ss_request_load(Int32(slot), dmSaveStateBridgeCB, ptr)
        if queued == 0 {
            Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            busySlot = nil
            statusBanner = "Saved in an earlier session"
            statusError = true
        }
    }

    func delete(slot: Int) {
        _ = dm_ss_delete_slot(Int32(slot))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        statusBanner = nil
        statusError = false
        reload()
    }
}

private final class CallbackBox {
    let handler: (Bool, String) -> Void
    init(_ handler: @escaping (Bool, String) -> Void) { self.handler = handler }
}

private func dmSaveStateBridgeCB(slot: Int32, isLoad: Int32, ok: Int32, msg: UnsafePointer<CChar>?, user: UnsafeMutableRawPointer?) {
    guard let user else { return }
    let box = Unmanaged<CallbackBox>.fromOpaque(user).takeRetainedValue()
    let text = msg.map { String(cString: $0) } ?? (ok != 0 ? "Done" : "Failed")
    box.handler(ok != 0, text)
}

private struct SlotScreenshotCard: View {
    let slot: SaveSlotModel
    let width: CGFloat
    let height: CGFloat
    let isBusy: Bool
    let onTap: () -> Void
    let onOverwrite: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let card = Button(action: onTap) {
            ZStack {
                if slot.occupied {
                    occupiedContent
                } else {
                    emptyContent
                }
                if isBusy {
                    Color.black.opacity(0.50)
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(
                    Color.white.opacity(slot.occupied ? 0.24 : 0.22),
                    style: slot.occupied
                        ? StrokeStyle(lineWidth: 1.0)
                        : StrokeStyle(lineWidth: 1.25, dash: [6, 5])
                )
            )
            .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
        }
        .buttonStyle(.plain)

        if slot.occupied && !isBusy {
            card
                .contentShape(.contextMenuPreview, shape)
                .contextMenu {
                    Button {
                        onOverwrite()
                    } label: {
                        Label("Overwrite", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
        } else {
            card
        }
    }

    @ViewBuilder
    private var occupiedContent: some View {
        ZStack(alignment: .bottomLeading) {
            if !slot.thumbPath.isEmpty, let uiImg = UIImage(contentsOfFile: slot.thumbPath) {
                Image(uiImage: uiImg)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                LinearGradient(
                    colors: [Color(white: 0.16), Color(white: 0.08)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(.white.opacity(0.24))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                colors: [.clear, .clear, Color.black.opacity(0.76)],
                startPoint: .top,
                endPoint: .bottom
            )

            if !slot.relativeTime.isEmpty {
                Text(slot.relativeTime)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }
        }
        .opacity(slot.liveSession ? 1.0 : 0.62)
    }

    private var emptyContent: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
            Color.black.opacity(0.28)
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
        }
    }
}

struct DmSaveStatesView: View {
    @StateObject private var store = SaveStatesStore()
    let gameTitle: String
    let dismiss: () -> Void

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > 560
            let cardW: CGFloat = isWide ? 182 : 164
            let cardH: CGFloat = round(cardW * 10.0 / 16.0)

            ZStack(alignment: .bottom) {
                // Tap anywhere on the live game above the floating strip to dismiss
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture { dismiss() }

                // Subtle bottom fade behind floating rectangles, seamless to physical screen edges
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.45), Color.black.opacity(0.80)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: cardH + 120)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)

                // Floating strip along the bottom edge
                VStack(alignment: .leading, spacing: 10) {
                    if let banner = store.statusBanner {
                        Text(banner)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(store.statusError ? Color(red: 1, green: 0.45, blue: 0.45) : .white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.horizontal, max(geo.safeAreaInsets.leading, 18))
                    }

                    let occupiedSlots = store.slots
                        .filter { $0.occupied }
                        .sorted { $0.timestampUnix > $1.timestampUnix }
                    let nextEmpty = store.slots.first(where: { !$0.occupied })

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            if let empty = nextEmpty {
                                SlotScreenshotCard(
                                    slot: empty,
                                    width: cardW,
                                    height: cardH,
                                    isBusy: store.busySlot == empty.id,
                                    onTap: { store.save(slot: empty.id) },
                                    onOverwrite: {},
                                    onDelete: {}
                                )
                            }
                            ForEach(occupiedSlots) { slot in
                                SlotScreenshotCard(
                                    slot: slot,
                                    width: cardW,
                                    height: cardH,
                                    isBusy: store.busySlot == slot.id,
                                    onTap: { store.load(slot: slot.id, dismiss: dismiss) },
                                    onOverwrite: { store.save(slot: slot.id) },
                                    onDelete: { store.delete(slot: slot.id) }
                                )
                            }
                        }
                        .padding(.leading, max(geo.safeAreaInsets.leading, 18))
                        .padding(.trailing, max(geo.safeAreaInsets.trailing, 18))
                        .padding(.vertical, 6)
                    }
                    .ignoresSafeArea(edges: .horizontal)
                }
                .padding(.bottom, max(geo.safeAreaInsets.bottom, 14))
            }
        }
        .onAppear { store.reload() }
    }
}

@_cdecl("dm_savestates_present_vc")
public func dmSaveStatesPresentVC(_ hostVC: UnsafeMutableRawPointer, _ titlePtr: UnsafePointer<CChar>?) {
    let vc = Unmanaged<UIViewController>.fromOpaque(hostVC).takeUnretainedValue()
    let title = titlePtr.map { String(cString: $0) } ?? "Save States"
    DispatchQueue.main.async {
        if vc.presentedViewController != nil { return }
        weak var presentedRef: UIViewController?
        let root = DmSaveStatesView(gameTitle: title) {
            presentedRef?.dismiss(animated: true)
        }
        let hosting = UIHostingController(rootView: root)
        hosting.modalPresentationStyle = .overFullScreen
        hosting.modalTransitionStyle = .crossDissolve
        hosting.view.backgroundColor = .clear
        presentedRef = hosting
        vc.present(hosting, animated: true)
    }
}
