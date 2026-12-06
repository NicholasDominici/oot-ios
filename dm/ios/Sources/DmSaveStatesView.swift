// Nintendo Switch Online-inspired Save States ("Suspend Points") overlay for iOS, iPadOS & iPhone Duo.
// Displays crisp Metal-captured game screenshots in a visual slot grid so players can tap any
// screenshot to hop right back into that exact moment, or save/overwrite/delete slots effortlessly.
import SwiftUI
import UIKit

private struct SaveSlotModel: Identifiable, Equatable {
    let id: Int
    let occupied: Bool
    let liveSession: Bool
    let timestampUnix: UInt64
    let guestNs: UInt64
    let frameCount: UInt64
    let compressedBytes: UInt64
    let threadCount: UInt32
    let gpuTexCount: UInt32
    let thumbPath: String
    let title: String
    let label: String

    init(from c: dm_ss_slot_info_t) {
        self.id = Int(c.slot)
        self.occupied = c.occupied != 0
        self.liveSession = c.live_session != 0
        self.timestampUnix = c.timestamp_unix
        self.guestNs = c.guest_ns
        self.frameCount = c.frame_count
        self.compressedBytes = c.compressed_bytes
        self.threadCount = c.thread_count
        self.gpuTexCount = c.gpu_tex_count
        self.thumbPath = withUnsafePointer(to: c.thumb_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: c.thumb_path)) {
                String(cString: $0)
            }
        }
        self.title = withUnsafePointer(to: c.title) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: c.title)) {
                String(cString: $0)
            }
        }
        self.label = withUnsafePointer(to: c.label) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: c.label)) {
                String(cString: $0)
            }
        }
    }

    var relativeTime: String {
        guard timestampUnix > 0 else { return "" }
        let dt = Date().timeIntervalSince1970 - Double(timestampUnix)
        if dt < 10 { return "Just now" }
        if dt < 60 { return "\(Int(dt))s ago" }
        if dt < 3600 { return "\(Int(dt / 60))m ago" }
        if dt < 86400 { return "\(Int(dt / 3600))h ago" }
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df.string(from: Date(timeIntervalSince1970: Double(timestampUnix)))
    }

    var sizeText: String {
        guard compressedBytes > 0 else { return "" }
        let mb = Double(compressedBytes) / 1_048_576.0
        if mb < 1.0 { return String(format: "%.0f KB", Double(compressedBytes) / 1024.0) }
        return String(format: "%.1f MB", mb)
    }
}

private final class SaveStatesStore: ObservableObject {
    @Published var slots: [SaveSlotModel] = []
    @Published var quickSlot: SaveSlotModel?
    @Published var busySlot: Int? = nil
    @Published var statusBanner: String? = nil
    @Published var statusError: Bool = false

    func reload() {
        var raw = Array(repeating: dm_ss_slot_info_t(), count: Int(DM_SS_MAX_SLOTS) + 1)
        let n = Int(dm_ss_list_slots(&raw, Int32(raw.count)))
        let all = (0..<n).map { SaveSlotModel(from: raw[$0]) }
        self.quickSlot = all.first(where: { $0.id == 0 && $0.occupied })
        self.slots = all.filter { $0.id >= 1 }
    }

    func save(slot: Int, onDone: ((Bool) -> Void)? = nil) {
        guard busySlot == nil else { return }
        busySlot = slot
        statusBanner = slot == 0 ? "Capturing Quick Save…" : "Capturing Slot \(slot)…"
        statusError = false
        let box = CallbackBox { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busySlot = nil
                self.statusBanner = msg
                self.statusError = !ok
                self.reload()
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
                onDone?(ok)
            }
        }
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let queued = dm_ss_request_save(Int32(slot), dmSaveStateBridgeCB, ptr)
        if queued == 0 {
            Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            busySlot = nil
            statusBanner = "Save already in progress"
            statusError = true
            onDone?(false)
        }
    }

    func load(slot: Int, dismiss: @escaping () -> Void) {
        guard busySlot == nil else { return }
        busySlot = slot
        statusBanner = slot == 0 ? "Hopping into Quick Save…" : "Hopping into Slot \(slot)…"
        statusError = false
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let box = CallbackBox { [weak self] ok, msg in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busySlot = nil
                self.statusBanner = msg
                self.statusError = !ok
                if ok {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
            }
        }
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let queued = dm_ss_request_load(Int32(slot), dmSaveStateBridgeCB, ptr)
        if queued == 0 {
            Unmanaged<CallbackBox>.fromOpaque(ptr).release()
            busySlot = nil
            statusBanner = "Slot is not resumable in this session"
            statusError = true
        }
    }

    func delete(slot: Int) {
        _ = dm_ss_delete_slot(Int32(slot))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        statusBanner = slot == 0 ? "Cleared Quick Save" : "Deleted Slot \(slot)"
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
    let isBusy: Bool
    let onTap: () -> Void
    let onOverwrite: () -> Void
    let onDelete: () -> Void

    private var accentColor: Color {
        slot.id == 0
            ? Color(red: 0.96, green: 0.77, blue: 0.28)   // Triforce gold for Quick Save
            : Color(red: 0.90, green: 0.08, blue: 0.14)   // Nintendo Switch crimson
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onTap) {
                ZStack {
                    if slot.occupied {
                        occupiedContent
                    } else {
                        emptyContent
                    }
                    if isBusy {
                        Color.black.opacity(0.55)
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.1)
                    }
                }
                .frame(maxWidth: .infinity)
                .aspectRatio(16.0 / 10.0, contentMode: .fill)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            slot.occupied
                                ? (slot.liveSession ? accentColor.opacity(0.85) : Color.white.opacity(0.22))
                                : Color.white.opacity(0.18),
                            style: slot.occupied
                                ? StrokeStyle(lineWidth: slot.liveSession ? 2.0 : 1.0)
                                : StrokeStyle(lineWidth: 1.2, dash: [6, 5])
                        )
                )
                .shadow(color: .black.opacity(slot.occupied ? 0.45 : 0.2), radius: 10, y: 5)
            }
            .buttonStyle(.plain)

            if slot.occupied && !isBusy {
                Menu {
                    Button {
                        onOverwrite()
                    } label: {
                        Label("Overwrite Slot", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Label("Delete State", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.black.opacity(0.60))
                        .padding(7)
                }
                .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var occupiedContent: some View {
        GeometryReader { cardGeo in
            ZStack {
                if !slot.thumbPath.isEmpty, let uiImg = UIImage(contentsOfFile: slot.thumbPath) {
                    Image(uiImage: uiImg)
                        .resizable()
                        .scaledToFill()
                        .frame(width: cardGeo.size.width, height: cardGeo.size.height)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color(white: 0.16), Color(white: 0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white.opacity(0.25))
                }

                // Bottom gradient scrim for crisp typography
                LinearGradient(
                    colors: [.clear, .clear, Color.black.opacity(0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack {
                    HStack(spacing: 5) {
                        Text(slot.id == 0 ? "QUICK" : "SLOT \(slot.id)")
                            .font(.system(size: 10, weight: .heavy, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(accentColor.opacity(0.94), in: Capsule())
                            .fixedSize()

                        if slot.liveSession {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(Color(red: 0.25, green: 0.92, blue: 0.52))
                                    .frame(width: 6, height: 6)
                                Text("LIVE")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.60), in: Capsule())
                            .fixedSize()
                        }
                        Spacer(minLength: 0)
                    }
                    .padding([.top, .leading], 8)
                    .padding(.trailing, 32)

                    Spacer(minLength: 0)

                    HStack(alignment: .bottom, spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(slot.relativeTime.isEmpty ? slot.label : slot.relativeTime)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if !slot.sizeText.isEmpty {
                                Text(slot.sizeText)
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        if slot.liveSession {
                            HStack(spacing: 3) {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 8.5, weight: .bold))
                                Text("Hop In")
                                    .font(.system(size: 10.5, weight: .bold))
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white, in: Capsule())
                            .fixedSize()
                        }
                    }
                    .padding(9)
                }
            }
        }
    }

    private var emptyContent: some View {
        ZStack {
            Color.white.opacity(0.06)
            VStack(spacing: 6) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
                Text("Save to Slot \(slot.id)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.72))
            }
        }
    }
}

struct DmSaveStatesView: View {
    @StateObject private var store = SaveStatesStore()
    let gameTitle: String
    let dismiss: () -> Void

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > 580
            let cols = Array(
                repeating: GridItem(.flexible(), spacing: 14),
                count: isWide ? 4 : 2
            )

            ZStack {
                Color.black.opacity(0.72)
                    .ignoresSafeArea()
                    .background(.ultraThinMaterial)

                VStack(spacing: 14) {
                    // Header bar (Nintendo Switch Online Suspend Points aesthetic)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text("SUSPEND POINTS")
                                    .font(.system(size: 10, weight: .heavy, design: .rounded))
                                    .tracking(1.1)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(red: 0.90, green: 0.08, blue: 0.14), in: Capsule())
                                if let banner = store.statusBanner {
                                    Text(banner)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(store.statusError ? Color(red: 1, green: 0.45, blue: 0.45) : Color(red: 0.45, green: 0.95, blue: 0.65))
                                        .lineLimit(1)
                                }
                            }
                            Text(gameTitle.isEmpty ? "Save States" : gameTitle)
                                .font(.system(size: isWide ? 20 : 17, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }

                        Spacer()

                        Button {
                            let target = Int(dm_ss_find_next_empty_slot())
                            store.save(slot: target)
                        } label: {
                            Label("New State", systemImage: "camera.aperture")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color(red: 0.90, green: 0.08, blue: 0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .disabled(store.busySlot != nil)

                        Button(action: dismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.white.opacity(0.16), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 16)

                    // Screenshot gallery grid
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if let quick = store.quickSlot {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("QUICK SAVE")
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .tracking(1.0)
                                        .foregroundStyle(.white.opacity(0.6))
                                    SlotScreenshotCard(
                                        slot: quick,
                                        isBusy: store.busySlot == 0,
                                        onTap: { store.load(slot: 0, dismiss: dismiss) },
                                        onOverwrite: { store.save(slot: 0) },
                                        onDelete: { store.delete(slot: 0) }
                                    )
                                    .frame(width: isWide ? 240 : nil)
                                }
                            }

                            LazyVGrid(columns: cols, spacing: 14) {
                                ForEach(store.slots) { slot in
                                    SlotScreenshotCard(
                                        slot: slot,
                                        isBusy: store.busySlot == slot.id,
                                        onTap: {
                                            if slot.occupied {
                                                store.load(slot: slot.id, dismiss: dismiss)
                                            } else {
                                                store.save(slot: slot.id)
                                            }
                                        },
                                        onOverwrite: { store.save(slot: slot.id) },
                                        onDelete: { store.delete(slot: slot.id) }
                                    )
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 20)
                    }
                }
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
