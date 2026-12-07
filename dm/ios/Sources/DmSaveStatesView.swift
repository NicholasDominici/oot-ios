// Frosted-glass floating Save States dock over the live game (iOS, iPadOS & iPhone Duo).
// Supports both touch and full gamepad navigation:
//   - Touch: tap screenshot to load, tap + / header Save to save, press-and-hold for Overwrite/Delete, tap outside dock to dismiss.
//   - Gamepad: ZL+ZR+Minus toggles dock; D-pad/Left Stick glides focus ring; A loads/saves; X quick-saves; Y or hold A for Overwrite/Delete; B dismisses.
import SwiftUI
import UIKit
import QuartzCore

private let kBtnA: UInt64     = 1 << 0
private let kBtnB: UInt64     = 1 << 1
private let kBtnX: UInt64     = 1 << 2
private let kBtnY: UInt64     = 1 << 3
private let kBtnLeft: UInt64  = 1 << 12
private let kBtnUp: UInt64    = 1 << 13
private let kBtnRight: UInt64 = 1 << 14
private let kBtnDown: UInt64  = 1 << 15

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
        guard timestampUnix > 0 else { return "Saved" }
        let dt = max(0, Date().timeIntervalSince1970 - Double(timestampUnix))
        if dt < 10 { return "Just now" }
        if dt < 60 { return "\(Int(dt))s ago" }
        if dt < 3600 { return "\(Int(dt / 60))m ago" }
        if dt < 86400 { return "\(Int(dt / 3600))h ago" }
        let days = Int(dt / 86400)
        return days == 1 ? "1d ago" : "\(days)d ago"
    }
}

private final class SaveStatesHitRegion {
    var dockFrame: CGRect = .zero
    var actionPillFrame: CGRect = .zero
    var gameViewport: CGRect = .zero
}

private final class SaveStatesStore: ObservableObject {
    @Published var slots: [SaveSlotModel] = []
    @Published var busySlot: Int? = nil
    @Published var statusBanner: String? = nil
    @Published var statusError: Bool = false
    @Published var gameViewport: CGRect = .zero

    // Gamepad focus & inline action pill state
    @Published var focusIndex: Int? = nil
    @Published var actionSlotId: Int? = nil
    @Published var actionSelection: Int = 0   // 0 = Overwrite, 1 = Delete
    @Published var flashedSlotId: Int? = nil

    // Save swoop animation state
    @Published var hiddenLandingSlot: Int? = nil
    @Published var landedPopSlot: Int? = nil
    var cardFrames: [Int: CGRect] = [:]

    private var timer: Timer?
    private var prevButtons: UInt64 = 0
    private var initializedPoll = false
    private var navDir: Int = 0
    private var navNextTime: TimeInterval = 0
    private var aDownTime: TimeInterval? = nil
    private var aHoldFired = false
    private var dismissAction: (() -> Void)?

    // Occupied slots first in crisp Slot 1, Slot 2, Slot 3… order, followed by trailing "+ Save State" card
    var displayItems: [SaveSlotModel] {
        let occupied = slots.filter { $0.occupied }.sorted { $0.id < $1.id }
        var out = occupied
        if let empty = slots.first(where: { !$0.occupied }) {
            out.append(empty)
        }
        return out
    }

    var firstEmptySlotId: Int? {
        slots.first(where: { !$0.occupied })?.id
    }

    func reload() {
        var raw = Array(repeating: dm_ss_slot_info_t(), count: Int(DM_SS_MAX_SLOTS) + 1)
        let n = Int(dm_ss_list_slots(&raw, Int32(raw.count)))
        let all = (0..<n).map { SaveSlotModel(from: raw[$0]) }
        self.slots = all.filter { $0.id >= 1 }
        clampFocus()
        refreshGameViewport()
    }

    func refreshGameViewport() {
        if let win = activeOverlayWindow() {
            let rect = gameViewportRect(in: win)
            if rect != gameViewport {
                gameViewport = rect
            }
        }
    }

    func clampFocus() {
        let count = displayItems.count
        if count == 0 {
            focusIndex = nil
        } else if let idx = focusIndex, idx >= count {
            focusIndex = count - 1
        }
    }

    func triggerFlash(slotId: Int) {
        flashedSlotId = slotId
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            if self?.flashedSlotId == slotId {
                withAnimation(.easeOut(duration: 0.14)) {
                    self?.flashedSlotId = nil
                }
            }
        }
    }

    func startGamepad(initialFocus: Bool, dismiss: @escaping () -> Void) {
        _ = initialFocus
        self.dismissAction = dismiss
        if !displayItems.isEmpty {
            self.focusIndex = 0
        }
        dm_ss_input_hold(1)
        initializedPoll = false
        navDir = 0
        aDownTime = nil
        aHoldFired = false
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.pollGamepad()
        }
    }

    func stopGamepad() {
        timer?.invalidate()
        timer = nil
        dm_ss_input_hold(0)
    }

    private func pollGamepad() {
        var b: UInt64 = 0
        var axes: [Int32] = [0, 0, 0, 0]
        dm_ss_input_peek(&b, &axes)

        let now = CACurrentMediaTime()
        if !initializedPoll {
            prevButtons = b
            initializedPoll = true
            return
        }

        let pressed = b & ~prevButtons
        let released = ~b & prevButtons
        prevButtons = b

        let items = displayItems
        guard !items.isEmpty else {
            if (pressed & kBtnB) != 0 { dismissAction?() }
            return
        }

        let lx = axes[0]
        let ly = axes[1]
        var hDir = 0
        if (b & kBtnLeft) != 0 || lx < -14000 { hDir = -1 }
        else if (b & kBtnRight) != 0 || lx > 14000 { hDir = 1 }
        var vDir = 0
        if (b & kBtnUp) != 0 || ly > 14000 { vDir = -1 }
        else if (b & kBtnDown) != 0 || ly < -14000 { vDir = 1 }

        if let actSlot = actionSlotId {
            let dir = hDir != 0 ? hDir : vDir
            if dir != 0 {
                if dir != navDir {
                    navDir = dir
                    navNextTime = now + 0.30
                    actionSelection = (actionSelection == 0) ? 1 : 0
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } else if now >= navNextTime {
                    navNextTime = now + 0.16
                    actionSelection = (actionSelection == 0) ? 1 : 0
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            } else {
                navDir = 0
            }

            if (pressed & kBtnB) != 0 {
                withAnimation(.easeOut(duration: 0.14)) { actionSlotId = nil }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                return
            }
            if (pressed & kBtnA) != 0 {
                let choice = actionSelection
                withAnimation(.easeOut(duration: 0.14)) { actionSlotId = nil }
                if choice == 0 {
                    save(slot: actSlot)
                } else {
                    delete(slot: actSlot)
                }
                return
            }
            return
        }

        if hDir != 0 {
            if focusIndex == nil {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { focusIndex = 0 }
                navDir = hDir
                navNextTime = now + 0.32
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else if hDir != navDir {
                navDir = hDir
                navNextTime = now + 0.32
                moveFocus(by: hDir, count: items.count)
            } else if now >= navNextTime {
                navNextTime = now + 0.14
                moveFocus(by: hDir, count: items.count)
            }
        } else {
            navDir = 0
        }

        if (pressed & kBtnB) != 0 {
            dismissAction?()
            return
        }

        // X: Quick-Save into next empty slot (or open Overwrite/Delete if all full)
        if (pressed & kBtnX) != 0 {
            if busySlot == nil {
                if let emptyId = firstEmptySlotId {
                    save(slot: emptyId)
                } else {
                    if focusIndex == nil { focusIndex = 0 }
                    if let idx = focusIndex, idx < items.count, items[idx].occupied {
                        openActionPill(for: items[idx].id)
                    }
                }
            }
            return
        }

        // Y: Open Overwrite / Delete on focused occupied card
        if (pressed & kBtnY) != 0 {
            if focusIndex == nil { focusIndex = 0 }
            if let idx = focusIndex, idx < items.count, items[idx].occupied {
                openActionPill(for: items[idx].id)
            }
            return
        }

        // A: immediate save on empty card, or short-press load / 0.42s hold for Overwrite/Delete
        if (pressed & kBtnA) != 0 {
            if focusIndex == nil {
                withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) { focusIndex = 0 }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                return
            }
            if let idx = focusIndex, idx < items.count {
                let item = items[idx]
                if !item.occupied {
                    triggerFlash(slotId: item.id)
                    save(slot: item.id)
                    aDownTime = nil
                    aHoldFired = false
                } else {
                    aDownTime = now
                    aHoldFired = false
                }
            }
        }

        if let t0 = aDownTime, !aHoldFired, (b & kBtnA) != 0 {
            if now - t0 >= 0.42 {
                aHoldFired = true
                aDownTime = nil
                if let idx = focusIndex, idx < items.count, items[idx].occupied {
                    openActionPill(for: items[idx].id)
                }
            }
        }

        if (released & kBtnA) != 0 {
            if let _ = aDownTime, !aHoldFired {
                aDownTime = nil
                if let idx = focusIndex, idx < items.count, items[idx].occupied, let dismiss = dismissAction {
                    triggerFlash(slotId: items[idx].id)
                    load(slot: items[idx].id, dismiss: dismiss)
                }
            }
            aDownTime = nil
            aHoldFired = false
        }
    }

    private func moveFocus(by delta: Int, count: Int) {
        let cur = focusIndex ?? 0
        let next = max(0, min(count - 1, cur + delta))
        if next != cur {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                focusIndex = next
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    private func openActionPill(for slotId: Int) {
        actionSelection = 0
        withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
            actionSlotId = slotId
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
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
                if ok {
                    if self.focusIndex != nil,
                       let newIdx = self.displayItems.firstIndex(where: { $0.id == slot }) {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                            self.focusIndex = newIdx
                        }
                    }
                    self.hiddenLandingSlot = slot
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    let thumbPath = self.slots.first(where: { $0.id == slot })?.thumbPath ?? ""
                    DispatchQueue.main.async { [weak self] in
                        self?.playSaveScreenshotAnimation(slot: slot, thumbPath: thumbPath)
                    }
                } else {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                }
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
            statusBanner = "Slot unavailable"
            statusError = true
        }
    }

    private func activeOverlayWindow() -> UIWindow? {
        if let w = g_ss_presented_vc?.view.window { return w }
        for scene in UIApplication.shared.connectedScenes {
            if let ws = scene as? UIWindowScene, ws.activationState == .foregroundActive {
                if let kw = ws.windows.first(where: { $0.isKeyWindow }) { return kw }
                if let first = ws.windows.first { return first }
            }
        }
        return nil
    }

    private static func findMetalLayer(in layer: CALayer?) -> CALayer? {
        guard let layer else { return nil }
        if layer is CAMetalLayer, layer.bounds.width > 1.0, layer.bounds.height > 1.0 {
            return layer
        }
        if let subs = layer.sublayers {
            for sub in subs {
                if let hit = findMetalLayer(in: sub) { return hit }
            }
        }
        return nil
    }

    private func gameViewportRect(in win: UIWindow) -> CGRect {
        if let ml = Self.findMetalLayer(in: win.rootViewController?.view.layer) {
            let r = win.layer.convert(ml.bounds, from: ml)
            if !r.isEmpty && !r.isInfinite && r.width > 40.0 && r.height > 40.0 {
                return r
            }
        }
        return win.bounds
    }

    private func playSaveScreenshotAnimation(slot: Int, thumbPath: String) {
        guard let win = activeOverlayWindow(), let destRect = cardFrames[slot], !destRect.isEmpty else {
            hiddenLandingSlot = nil
            return
        }
        let gameRect = gameViewportRect(in: win)
        let thumb = !thumbPath.isEmpty ? UIImage(contentsOfFile: thumbPath) : nil

        let flash = UIView(frame: gameRect)
        flash.backgroundColor = .white
        flash.alpha = 0.85
        flash.isUserInteractionEnabled = false
        win.addSubview(flash)
        UIView.animate(withDuration: 0.20, delay: 0.0, options: .curveEaseOut, animations: {
            flash.alpha = 0.0
        }, completion: { _ in
            flash.removeFromSuperview()
        })

        let flyWrap = UIView(frame: gameRect)
        flyWrap.isUserInteractionEnabled = false
        flyWrap.backgroundColor = .clear
        flyWrap.layer.shadowColor = UIColor.black.cgColor
        flyWrap.layer.shadowOpacity = 0.0
        flyWrap.layer.shadowRadius = 18.0
        flyWrap.layer.shadowOffset = CGSize(width: 0, height: 8)

        let flyImg = UIImageView(frame: flyWrap.bounds)
        flyImg.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        flyImg.contentMode = .scaleAspectFill
        flyImg.clipsToBounds = true
        flyImg.image = thumb
        flyImg.backgroundColor = UIColor(white: 0.10, alpha: 1.0)
        flyImg.layer.cornerRadius = 0.0
        flyImg.layer.cornerCurve = .continuous
        flyImg.layer.borderColor = UIColor.white.cgColor
        flyImg.layer.borderWidth = 3.0
        flyWrap.addSubview(flyImg)
        win.addSubview(flyWrap)

        let insetX = min(18.0, gameRect.width * 0.04)
        let insetY = min(18.0, gameRect.height * 0.04)
        let liftedRect = gameRect.insetBy(dx: insetX, dy: insetY)

        UIView.animate(withDuration: 0.13, delay: 0.0, options: .curveEaseOut, animations: {
            flyWrap.frame = liftedRect
            flyWrap.layer.shadowOpacity = 0.42
            flyImg.layer.cornerRadius = 16.0
        }, completion: { [weak self] _ in
            UIView.animate(
                withDuration: 0.42,
                delay: 0.03,
                usingSpringWithDamping: 0.84,
                initialSpringVelocity: 0.35,
                options: .curveEaseInOut,
                animations: {
                    let target = self?.cardFrames[slot] ?? destRect
                    flyWrap.frame = target
                    flyWrap.layer.shadowRadius = 10.0
                    flyWrap.layer.shadowOffset = CGSize(width: 0, height: 4)
                    flyImg.layer.cornerRadius = 12.0
                    flyImg.layer.borderWidth = 1.0
                    flyImg.layer.borderColor = UIColor(white: 1.0, alpha: 0.24).cgColor
                },
                completion: { [weak self] _ in
                    flyWrap.removeFromSuperview()
                    guard let self else { return }
                    self.hiddenLandingSlot = nil
                    self.landedPopSlot = slot
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                        withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                            if self?.landedPopSlot == slot {
                                self?.landedPopSlot = nil
                            }
                        }
                    }
                }
            )
        })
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

private struct SlotFramePreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct SlotScreenshotCard: View {
    let slot: SaveSlotModel
    let width: CGFloat
    let height: CGFloat
    let isFocused: Bool
    let isFlashed: Bool
    let isBusy: Bool
    let isHiddenForLanding: Bool
    let isLandingPop: Bool
    let focusNamespace: Namespace.ID
    let onTap: () -> Void
    let onOverwrite: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let ringShape = RoundedRectangle(cornerRadius: 13.5, style: .continuous)
        let card = Button(action: onTap) {
            ZStack {
                if slot.occupied {
                    occupiedContent
                } else {
                    emptyContent
                }
                if isFlashed {
                    Color.white.opacity(0.32)
                }
                if isBusy {
                    Color.black.opacity(0.52)
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(width: width, height: height)
            .clipShape(shape)
            .overlay(
                Group {
                    if !isFocused {
                        shape.strokeBorder(
                            Color.white.opacity(slot.occupied ? 0.20 : 0.24),
                            style: slot.occupied
                                ? StrokeStyle(lineWidth: 1.0)
                                : StrokeStyle(lineWidth: 1.0, dash: [5, 4])
                        )
                    }
                }
            )
            .overlay(
                Group {
                    if isFocused {
                        ringShape
                            .stroke(Color.white.opacity(0.98), lineWidth: 2.5)
                            .padding(-2.5)
                            .shadow(color: Color(red: 0.55, green: 0.85, blue: 1.0).opacity(0.82), radius: 10, x: 0, y: 0)
                            .matchedGeometryEffect(id: "focusRing", in: focusNamespace)
                    }
                }
            )
            .scaleEffect((isFocused ? 1.032 : 1.0) * (isLandingPop ? 1.035 : 1.0) * (isFlashed ? 0.955 : 1.0))
            .opacity(isHiddenForLanding ? 0.0 : 1.0)
            .animation(.spring(response: 0.24, dampingFraction: 0.80), value: isFocused)
            .animation(.easeOut(duration: 0.14), value: isFlashed)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: SlotFramePreferenceKey.self, value: [slot.id: proxy.frame(in: .global)])
                }
            )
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
                    .opacity(isFocused ? (slot.liveSession ? 1.0 : 0.90) : (slot.liveSession ? 0.80 : 0.70))
            } else {
                LinearGradient(
                    colors: [Color(red: 0.15, green: 0.16, blue: 0.20), Color(red: 0.07, green: 0.075, blue: 0.095)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(.white.opacity(0.24))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.42),
                    .init(color: Color.black.opacity(0.80), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Top-left "Slot N" translucent pill badge (matches promo video)
            VStack {
                HStack {
                    Text("Slot \(slot.id)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.56), in: Capsule())
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(7)

            Text(slot.relativeTime)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.84))
                .shadow(color: .black.opacity(0.65), radius: 2, y: 1)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
        }
    }

    private var emptyContent: some View {
        ZStack(alignment: .bottomLeading) {
            Color.white.opacity(0.065)

            Image(systemName: "plus")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white.opacity(isFocused ? 0.98 : 0.72))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .offset(y: -4)

            VStack {
                HStack {
                    Text("New")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.78))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.12), in: Capsule())
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
            .padding(7)

            Text("Save State")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.white.opacity(isFocused ? 0.92 : 0.56))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
        }
    }
}

struct DmSaveStatesView: View {
    @StateObject private var store = SaveStatesStore()
    @Namespace private var focusNS
    @State private var appeared = false
    let gameTitle: String
    let openedByGamepad: Bool
    fileprivate let hitRegion: SaveStatesHitRegion
    let dismiss: () -> Void

    fileprivate init(gameTitle: String, openedByGamepad: Bool = false, hitRegion: SaveStatesHitRegion = SaveStatesHitRegion(), dismiss: @escaping () -> Void) {
        self.gameTitle = gameTitle
        self.openedByGamepad = openedByGamepad
        self.hitRegion = hitRegion
        self.dismiss = dismiss
    }

    private func hintText(items: [SaveSlotModel]) -> String {
        if store.actionSlotId != nil {
            return "A  Confirm   •   B  Back"
        }
        if let idx = store.focusIndex, idx < items.count, !items[idx].occupied {
            return "A  Save   •   B  Close"
        }
        return "A  Load   •   X  Save"
    }

    var body: some View {
        GeometryReader { geo in
            let fullRect = CGRect(origin: .zero, size: geo.size)
            let gameRect: CGRect = (store.gameViewport.width > 40 && store.gameViewport.height > 40)
                ? store.gameViewport
                : fullRect

            let horizMargin: CGFloat = gameRect.width > 500 ? 22 : 12
            let maxDockW = min(gameRect.width - horizMargin * 2, 620)
            let targetDockW = max(min(gameRect.width - 16, 340), min(maxDockW, round(gameRect.width * 0.84)))
            let dockW = min(targetDockW, gameRect.width - 16)
            let sidePad: CGFloat = dockW > 420 ? 16 : 12
            let cardGap: CGFloat = dockW > 420 ? 12 : 9
            let innerW = dockW - sidePad * 2
            let cardW = max(96, min(184, floor((innerW - cardGap * 2) / 3)))
            let cardH = round(cardW * 192.0 / 336.0)
            let cornerR: CGFloat = dockW > 420 ? 20 : 17
            let headerH: CGFloat = 32
            let scrollH = cardH + 20
            let dockH = headerH + scrollH + 4
            let items = store.displayItems

            let safeBottomLimit = geo.size.height - max(geo.safeAreaInsets.bottom, 10)
            let dockBottom = min(gameRect.maxY - 12, safeBottomLimit)
            let dockCenterX = gameRect.midX
            let dockY = max(gameRect.minY + 8, dockBottom - dockH)
            let dockRect = CGRect(x: dockCenterX - dockW / 2, y: dockY, width: dockW, height: dockH)
            let pillRect: CGRect = store.actionSlotId != nil
                ? CGRect(x: dockCenterX - 130, y: max(gameRect.minY + 4, dockY - 54), width: 260, height: 48)
                : .zero
            let _ = {
                hitRegion.gameViewport = gameRect
                hitRegion.dockFrame = dockRect
                hitRegion.actionPillFrame = pillRect
            }()
            let showGamepadHints = (store.focusIndex != nil || openedByGamepad || store.actionSlotId != nil)

            ZStack(alignment: .topLeading) {
                // Tap anywhere inside the live game viewport outside the floating dock to dismiss
                // (never covers the bottom-half DS Mode touch gamepad)
                Color.black.opacity(0.001)
                    .frame(width: gameRect.width, height: gameRect.height)
                    .position(x: gameRect.midX, y: gameRect.midY)
                    .onTapGesture {
                        if store.actionSlotId != nil {
                            withAnimation(.easeOut(duration: 0.14)) { store.actionSlotId = nil }
                        } else {
                            dismiss()
                        }
                    }

                // Subtle bottom scrim anchored to live game viewport
                let fadeH = min(gameRect.height * 0.50, dockH + 86)
                LinearGradient(
                    colors: [.clear, Color.black.opacity(0.44)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(width: gameRect.width, height: fadeH)
                .position(x: gameRect.midX, y: gameRect.maxY - fadeH / 2)
                .opacity(appeared ? 1.0 : 0.0)
                .allowsHitTesting(false)

                // Inline Overwrite / Delete frosted pill directly above the dock
                if let actSlot = store.actionSlotId {
                    HStack(spacing: 7) {
                        Button {
                            withAnimation(.easeOut(duration: 0.14)) { store.actionSlotId = nil }
                            store.save(slot: actSlot)
                        } label: {
                            Label("Overwrite", systemImage: "arrow.triangle.2.circlepath")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(store.actionSelection == 0 ? .black : .white)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(store.actionSelection == 0 ? Color.white : Color.white.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            withAnimation(.easeOut(duration: 0.14)) { store.actionSlotId = nil }
                            store.delete(slot: actSlot)
                        } label: {
                            Label("Delete", systemImage: "trash")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(store.actionSelection == 1 ? .white : Color(red: 1, green: 0.42, blue: 0.42))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background(store.actionSelection == 1 ? Color(red: 0.88, green: 0.16, blue: 0.20) : Color.white.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(5)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                    .environment(\.colorScheme, .dark)
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 4)
                    .position(x: dockCenterX, y: dockY - 26)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                // Floating obsidian frosted-glass dock container (matches promo video UI)
                let dockShape = RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                VStack(spacing: 0) {
                    // Header row: "Save States" left + status pill + hints / Save pill right
                    HStack(spacing: 8) {
                        Text("Save States")
                            .font(.system(size: 14.5, weight: .semibold))
                            .tracking(-0.25)
                            .foregroundStyle(.white.opacity(0.94))

                        if let banner = store.statusBanner {
                            Text(banner)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(store.statusError ? Color(red: 1, green: 0.46, blue: 0.46) : .white.opacity(0.94))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(
                                    store.statusError
                                        ? Color(red: 0.88, green: 0.18, blue: 0.22).opacity(0.26)
                                        : Color.white.opacity(0.14),
                                    in: Capsule()
                                )
                        }

                        Spacer(minLength: 4)

                        if showGamepadHints {
                            Text(hintText(items: items))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.62))
                                .lineLimit(1)
                        } else if let emptyId = store.firstEmptySlotId {
                            Button {
                                store.save(slot: emptyId)
                            } label: {
                                Label("Save", systemImage: "plus")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, sidePad)
                    .frame(height: headerH)
                    .padding(.top, 2)

                    // Horizontal card strip with silky sliding focus ring
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: cardGap) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, slot in
                                    SlotScreenshotCard(
                                        slot: slot,
                                        width: cardW,
                                        height: cardH,
                                        isFocused: store.focusIndex == idx,
                                        isFlashed: store.flashedSlotId == slot.id,
                                        isBusy: store.busySlot == slot.id,
                                        isHiddenForLanding: store.hiddenLandingSlot == slot.id,
                                        isLandingPop: store.landedPopSlot == slot.id,
                                        focusNamespace: focusNS,
                                        onTap: {
                                            store.triggerFlash(slotId: slot.id)
                                            if slot.occupied {
                                                store.load(slot: slot.id, dismiss: dismiss)
                                            } else {
                                                store.save(slot: slot.id)
                                            }
                                        },
                                        onOverwrite: { store.save(slot: slot.id) },
                                        onDelete: { store.delete(slot: slot.id) }
                                    )
                                    .id(slot.id)
                                }
                            }
                            .frame(minWidth: innerW, alignment: .center)
                            .padding(.horizontal, sidePad)
                            .padding(.vertical, 10)
                        }
                        .frame(height: scrollH)
                        .onPreferenceChange(SlotFramePreferenceKey.self) { frames in
                            store.cardFrames = frames
                        }
                        .onChange(of: store.focusIndex) { _, newIdx in
                            if let i = newIdx, i < items.count {
                                withAnimation(.easeOut(duration: 0.20)) {
                                    proxy.scrollTo(items[i].id, anchor: .center)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 2)
                .frame(width: dockW, height: dockH)
                .background(
                    ZStack {
                        dockShape
                            .fill(.ultraThinMaterial)
                            .environment(\.colorScheme, .dark)
                        dockShape
                            .fill(Color(red: 0.07, green: 0.075, blue: 0.095).opacity(0.72))
                    }
                )
                .clipShape(dockShape)
                .overlay(
                    dockShape.strokeBorder(Color.white.opacity(0.22), lineWidth: 1.0)
                )
                .shadow(color: .black.opacity(0.48), radius: 22, x: 0, y: 8)
                .position(x: dockCenterX, y: dockY + dockH / 2)
                .offset(y: appeared ? 0 : 32)
                .opacity(appeared ? 1.0 : 0.0)
            }
        }
        .ignoresSafeArea()
        .onAppear {
            store.reload()
            store.startGamepad(initialFocus: openedByGamepad, dismiss: dismiss)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                appeared = true
            }
            DispatchQueue.main.async {
                store.refreshGameViewport()
            }
        }
        .onDisappear {
            store.stopGamepad()
        }
    }
}

private final class SaveStatesPassthroughView: UIView {
    let hitRegion: SaveStatesHitRegion

    init(hitRegion: SaveStatesHitRegion) {
        self.hitRegion = hitRegion
        super.init(frame: .zero)
        self.backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if hitRegion.dockFrame.contains(point) {
            return super.hitTest(point, with: event)
        }
        if !hitRegion.actionPillFrame.isEmpty && hitRegion.actionPillFrame.contains(point) {
            return super.hitTest(point, with: event)
        }
        let gameRect = (hitRegion.gameViewport.width > 40 && hitRegion.gameViewport.height > 40)
            ? hitRegion.gameViewport
            : bounds
        let isSplitDSMode = gameRect.maxY < bounds.height - 60.0
        if isSplitDSMode {
            if point.y >= gameRect.maxY { return nil }
        } else {
            let inTouchSideBand = (point.y >= bounds.height * 0.36) &&
                                  (point.x < bounds.width * 0.26 || point.x > bounds.width * 0.74)
            if inTouchSideBand { return nil }
        }
        return super.hitTest(point, with: event)
    }
}

private final class SaveStatesContainerController: UIViewController {
    private let hitRegion = SaveStatesHitRegion()
    private var hosting: UIHostingController<DmSaveStatesView>?
    private let gameTitle: String
    private let openedByGamepad: Bool
    private var dismissing = false

    init(gameTitle: String, openedByGamepad: Bool) {
        self.gameTitle = gameTitle
        self.openedByGamepad = openedByGamepad
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        self.view = SaveStatesPassthroughView(hitRegion: hitRegion)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = DmSaveStatesView(gameTitle: gameTitle, openedByGamepad: openedByGamepad, hitRegion: hitRegion) { [weak self] in
            self?.dismissOverlay()
        }
        let host = UIHostingController(rootView: root)
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)
        self.hosting = host
    }

    func present(in parent: UIViewController) {
        guard self.parent == nil else { return }
        parent.addChild(self)
        view.frame = parent.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.view.addSubview(view)
        didMove(toParent: parent)
    }

    func dismissOverlay() {
        guard !dismissing else { return }
        dismissing = true
        UIView.animate(withDuration: 0.16, delay: 0, options: .curveEaseIn, animations: {
            self.view.alpha = 0.0
        }, completion: { _ in
            if self.parent != nil {
                self.willMove(toParent: nil)
                self.view.removeFromSuperview()
                self.removeFromParent()
            } else if self.presentingViewController != nil {
                self.dismiss(animated: false)
            }
        })
    }
}

private weak var g_ss_presented_vc: SaveStatesContainerController?

private func presentSaveStates(on vc: UIViewController, title: String, byGamepad: Bool) {
    if vc.presentedViewController != nil { return }
    if let existing = g_ss_presented_vc, existing.parent != nil || existing.presentingViewController != nil { return }
    let container = SaveStatesContainerController(gameTitle: title, openedByGamepad: byGamepad)
    g_ss_presented_vc = container
    container.present(in: vc)
}

@_cdecl("dm_savestates_present_vc")
public func dmSaveStatesPresentVC(_ hostVC: UnsafeMutableRawPointer, _ titlePtr: UnsafePointer<CChar>?) {
    let vc = Unmanaged<UIViewController>.fromOpaque(hostVC).takeUnretainedValue()
    let title = titlePtr.map { String(cString: $0) } ?? "Save States"
    DispatchQueue.main.async {
        presentSaveStates(on: vc, title: title, byGamepad: false)
    }
}

@_cdecl("dm_savestates_toggle_vc")
public func dmSaveStatesToggleVC(_ hostVC: UnsafeMutableRawPointer, _ titlePtr: UnsafePointer<CChar>?) {
    let vc = Unmanaged<UIViewController>.fromOpaque(hostVC).takeUnretainedValue()
    let title = titlePtr.map { String(cString: $0) } ?? "Save States"
    DispatchQueue.main.async {
        if let active = g_ss_presented_vc, active.parent != nil || active.presentingViewController != nil {
            g_ss_presented_vc = nil
            active.dismissOverlay()
        } else {
            presentSaveStates(on: vc, title: title, byGamepad: true)
        }
    }
}
