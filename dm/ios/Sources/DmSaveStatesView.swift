// Minimal floating Save States strip over the live game (iOS, iPadOS & iPhone Duo).
// Supports both touch and full gamepad navigation:
//   - Touch: tap screenshot to resume, tap + to save, press-and-hold for Overwrite/Delete, tap game above to dismiss.
//   - Gamepad: ZL+ZR+Minus toggles strip; D-pad/Left Stick navigates; A resumes/saves; hold A or press X/Y for Overwrite/Delete; B dismisses.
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

    // Gamepad focus & inline action pill state
    @Published var focusIndex: Int? = nil
    @Published var actionSlotId: Int? = nil
    @Published var actionSelection: Int = 0   // 0 = Overwrite, 1 = Delete

    // Save swoop & load ripple animation state
    @Published var hiddenLandingSlot: Int? = nil
    @Published var landedPopSlot: Int? = nil
    var cardFrames: [Int: CGRect] = [:]
    private var loadOriginInWindow: CGPoint? = nil
    private var loadPreviewImage: UIImage? = nil

    private var timer: Timer?
    private var prevButtons: UInt64 = 0
    private var initializedPoll = false
    private var navDir: Int = 0
    private var navNextTime: TimeInterval = 0
    private var aDownTime: TimeInterval? = nil
    private var aHoldFired = false
    private var dismissAction: (() -> Void)?

    var displayItems: [SaveSlotModel] {
        let occupied = slots.filter { $0.occupied }.sorted { $0.timestampUnix > $1.timestampUnix }
        var out: [SaveSlotModel] = []
        if let empty = slots.first(where: { !$0.occupied }) {
            out.append(empty)
        }
        out.append(contentsOf: occupied)
        return out
    }

    func reload() {
        var raw = Array(repeating: dm_ss_slot_info_t(), count: Int(DM_SS_MAX_SLOTS) + 1)
        let n = Int(dm_ss_list_slots(&raw, Int32(raw.count)))
        let all = (0..<n).map { SaveSlotModel(from: raw[$0]) }
        self.slots = all.filter { $0.id >= 1 }
        clampFocus()
    }

    func clampFocus() {
        let count = displayItems.count
        if count == 0 {
            focusIndex = nil
        } else if let idx = focusIndex, idx >= count {
            focusIndex = count - 1
        }
    }

    func startGamepad(initialFocus: Bool, dismiss: @escaping () -> Void) {
        self.dismissAction = dismiss
        if initialFocus && !displayItems.isEmpty {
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

        // Direction from D-pad or Left Stick
        let lx = axes[0]
        let ly = axes[1]
        var hDir = 0
        if (b & kBtnLeft) != 0 || lx < -14000 { hDir = -1 }
        else if (b & kBtnRight) != 0 || lx > 14000 { hDir = 1 }
        var vDir = 0
        if (b & kBtnUp) != 0 || ly > 14000 { vDir = -1 }
        else if (b & kBtnDown) != 0 || ly < -14000 { vDir = 1 }

        // If inline Overwrite / Delete action pill is open, drive it directly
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

        // Strip navigation
        if hDir != 0 {
            if focusIndex == nil {
                focusIndex = 0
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

        // X or Y opens Overwrite/Delete on the focused occupied card
        if (pressed & (kBtnX | kBtnY)) != 0 {
            if focusIndex == nil { focusIndex = 0 }
            if let idx = focusIndex, idx < items.count, items[idx].occupied {
                openActionPill(for: items[idx].id)
            }
            return
        }

        // A: immediate save on "+", or short-press resume / 0.42s hold for Overwrite/Delete on occupied card
        if (pressed & kBtnA) != 0 {
            if focusIndex == nil {
                focusIndex = 0
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                return
            }
            if let idx = focusIndex, idx < items.count {
                let item = items[idx]
                if !item.occupied {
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
            withAnimation(.spring(response: 0.22, dampingFraction: 0.85)) {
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
        if let frame = cardFrames[slot], !frame.isEmpty {
            loadOriginInWindow = CGPoint(x: frame.midX, y: frame.midY)
        } else {
            loadOriginInWindow = nil
        }
        if let thumbPath = slots.first(where: { $0.id == slot })?.thumbPath, !thumbPath.isEmpty {
            loadPreviewImage = UIImage(contentsOfFile: thumbPath)
        } else {
            loadPreviewImage = nil
        }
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
                    self.playLoadRippleAnimation()
                    dismiss()
                } else {
                    self.loadOriginInWindow = nil
                    self.loadPreviewImage = nil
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
            loadOriginInWindow = nil
            loadPreviewImage = nil
            statusBanner = "Saved in an earlier session"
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

    // Apple-screenshot-style capture animation: crisp shutter flash over the live game viewport,
    // brief lifted-frame beat, then spring swoop directly into the saved slot card in the bottom strip.
    private func playSaveScreenshotAnimation(slot: Int, thumbPath: String) {
        guard let win = activeOverlayWindow(), let destRect = cardFrames[slot], !destRect.isEmpty else {
            hiddenLandingSlot = nil
            return
        }
        let gameRect = gameViewportRect(in: win)
        let thumb = !thumbPath.isEmpty ? UIImage(contentsOfFile: thumbPath) : nil

        // 1. Crisp shutter flash confined to the live game viewport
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

        // 2. Floating screenshot card that pops inward (Apple screenshot lift) and swoops into the slot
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
        flyImg.layer.borderWidth = 3.5
        flyWrap.addSubview(flyImg)
        win.addSubview(flyWrap)

        let insetX = min(18.0, gameRect.width * 0.04)
        let insetY = min(18.0, gameRect.height * 0.04)
        let liftedRect = gameRect.insetBy(dx: insetX, dy: insetY)

        UIView.animate(withDuration: 0.13, delay: 0.0, options: .curveEaseOut, animations: {
            flyWrap.frame = liftedRect
            flyWrap.layer.shadowOpacity = 0.42
            flyImg.layer.cornerRadius = 18.0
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
                    flyWrap.layer.shadowRadius = 12.0
                    flyWrap.layer.shadowOffset = CGSize(width: 0, height: 6)
                    flyImg.layer.cornerRadius = 14.0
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

    // Subtle full-screen ripple wave + soft visual shift into the newly restored game state.
    // Hosted directly on the UIWindow so it flows smoothly across the entire screen as the strip dismisses.
    private func playLoadRippleAnimation() {
        guard let win = activeOverlayWindow() else {
            loadOriginInWindow = nil
            loadPreviewImage = nil
            return
        }

        let winBounds = win.bounds
        let gameRect = gameViewportRect(in: win)
        let origin = loadOriginInWindow ?? CGPoint(x: gameRect.midX, y: gameRect.midY)
        let previewImg = loadPreviewImage
        loadOriginInWindow = nil
        loadPreviewImage = nil

        let fxHost = UIView(frame: winBounds)
        fxHost.isUserInteractionEnabled = false
        fxHost.backgroundColor = .clear
        fxHost.clipsToBounds = true
        win.addSubview(fxHost)

        let dx = max(origin.x, winBounds.width - origin.x)
        let dy = max(origin.y, winBounds.height - origin.y)
        let maxR = hypot(dx, dy) * 1.12
        let easeOut = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)

        // 1. Subtle shift-over veil over the game viewport: cross-dissolves + settles from a micro-zoom/drift
        if let previewImg {
            let veil = UIImageView(frame: gameRect)
            veil.contentMode = .scaleAspectFill
            veil.clipsToBounds = true
            veil.image = previewImg
            veil.alpha = 0.58
            veil.transform = CGAffineTransform(scaleX: 1.032, y: 1.032).concatenating(CGAffineTransform(translationX: 0, y: 6.0))
            fxHost.addSubview(veil)

            let shimmer = UIView(frame: gameRect)
            shimmer.backgroundColor = UIColor(red: 0.86, green: 0.95, blue: 1.0, alpha: 0.14)
            shimmer.alpha = 1.0
            fxHost.addSubview(shimmer)

            UIView.animate(withDuration: 0.40, delay: 0.0, options: .curveEaseOut, animations: {
                veil.transform = .identity
                veil.alpha = 0.0
                shimmer.alpha = 0.0
            }, completion: { _ in
                veil.removeFromSuperview()
                shimmer.removeFromSuperview()
            })
        }

        // 2. Two delicate concentric luminous ripple waves sweeping across the entire screen
        func spawnRing(delay: CFTimeInterval, dur: CFTimeInterval, startW: CGFloat, endW: CGFloat, peakAlpha: CGFloat, tint: UIColor) {
            let ring = CAShapeLayer()
            ring.frame = winBounds
            ring.fillColor = UIColor.clear.cgColor
            ring.strokeColor = tint.cgColor
            ring.lineWidth = startW
            ring.opacity = 0.0
            ring.shadowColor = tint.cgColor
            ring.shadowOpacity = 0.55
            ring.shadowRadius = 14.0
            ring.shadowOffset = .zero

            let r0 = CGRect(x: origin.x - 16.0, y: origin.y - 16.0, width: 32.0, height: 32.0)
            let r1 = CGRect(x: origin.x - maxR, y: origin.y - maxR, width: maxR * 2.0, height: maxR * 2.0)
            let p0 = UIBezierPath(ovalIn: r0).cgPath
            let p1 = UIBezierPath(ovalIn: r1).cgPath
            ring.path = p1
            fxHost.layer.addSublayer(ring)

            let begin = CACurrentMediaTime() + delay

            let pathAnim = CABasicAnimation(keyPath: "path")
            pathAnim.fromValue = p0
            pathAnim.toValue = p1

            let widthAnim = CABasicAnimation(keyPath: "lineWidth")
            widthAnim.fromValue = startW
            widthAnim.toValue = endW

            let opAnim = CAKeyframeAnimation(keyPath: "opacity")
            opAnim.values = [0.0, peakAlpha, peakAlpha * 0.65, 0.0]
            opAnim.keyTimes = [0.0, 0.14, 0.55, 1.0]

            let grp = CAAnimationGroup()
            grp.animations = [pathAnim, widthAnim, opAnim]
            grp.duration = dur
            grp.beginTime = begin
            grp.timingFunction = easeOut
            grp.fillMode = .both
            grp.isRemovedOnCompletion = false
            ring.add(grp, forKey: "ssRipple")
        }

        spawnRing(delay: 0.00, dur: 0.58, startW: 30.0, endW: 2.0, peakAlpha: 0.36, tint: UIColor(red: 0.88, green: 0.96, blue: 1.0, alpha: 1.0))
        spawnRing(delay: 0.08, dur: 0.56, startW: 14.0, endW: 1.0, peakAlpha: 0.22, tint: .white)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.70) {
            fxHost.removeFromSuperview()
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
    let isBusy: Bool
    let isHiddenForLanding: Bool
    let isLandingPop: Bool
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
                    isFocused ? Color.white : Color.white.opacity(slot.occupied ? 0.24 : 0.22),
                    style: isFocused
                        ? StrokeStyle(lineWidth: 2.5)
                        : (slot.occupied
                            ? StrokeStyle(lineWidth: 1.0)
                            : StrokeStyle(lineWidth: 1.25, dash: [6, 5]))
                )
            )
            .shadow(color: isFocused ? Color.white.opacity(0.28) : Color.black.opacity(0.45),
                    radius: isFocused ? 14 : 12, y: isFocused ? 4 : 6)
            .scaleEffect((isFocused ? 1.04 : 1.0) * (isLandingPop ? 1.035 : 1.0))
            .opacity(isHiddenForLanding ? 0.0 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.82), value: isFocused)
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
                .foregroundStyle(.white.opacity(isFocused ? 0.96 : 0.72))
        }
    }
}

struct DmSaveStatesView: View {
    @StateObject private var store = SaveStatesStore()
    let gameTitle: String
    let openedByGamepad: Bool
    let dismiss: () -> Void

    init(gameTitle: String, openedByGamepad: Bool = false, dismiss: @escaping () -> Void) {
        self.gameTitle = gameTitle
        self.openedByGamepad = openedByGamepad
        self.dismiss = dismiss
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > 560
            let cardW: CGFloat = isWide ? 182 : 164
            let cardH: CGFloat = round(cardW * 10.0 / 16.0)
            let items = store.displayItems

            ZStack(alignment: .bottom) {
                // Tap anywhere on the live game above the floating strip to dismiss
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .onTapGesture {
                        if store.actionSlotId != nil {
                            store.actionSlotId = nil
                        } else {
                            dismiss()
                        }
                    }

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
                    if let actSlot = store.actionSlotId {
                        HStack(spacing: 8) {
                            Button {
                                store.actionSlotId = nil
                                store.save(slot: actSlot)
                            } label: {
                                Label("Overwrite", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(store.actionSelection == 0 ? .black : .white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(store.actionSelection == 0 ? Color.white : Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)

                            Button {
                                store.actionSlotId = nil
                                store.delete(slot: actSlot)
                            } label: {
                                Label("Delete", systemImage: "trash")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(store.actionSelection == 1 ? .white : Color(red: 1, green: 0.42, blue: 0.42))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(store.actionSelection == 1 ? Color(red: 0.88, green: 0.16, blue: 0.20) : Color.white.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .environment(\.colorScheme, .dark)
                        .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                        .padding(.leading, max(geo.safeAreaInsets.leading, 18))
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                    } else if let banner = store.statusBanner {
                        Text(banner)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(store.statusError ? Color(red: 1, green: 0.45, blue: 0.45) : .white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.horizontal, max(geo.safeAreaInsets.leading, 18))
                    }

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, slot in
                                    SlotScreenshotCard(
                                        slot: slot,
                                        width: cardW,
                                        height: cardH,
                                        isFocused: store.focusIndex == idx,
                                        isBusy: store.busySlot == slot.id,
                                        isHiddenForLanding: store.hiddenLandingSlot == slot.id,
                                        isLandingPop: store.landedPopSlot == slot.id,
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
                                    .id(slot.id)
                                }
                            }
                            .padding(.leading, max(geo.safeAreaInsets.leading, 18))
                            .padding(.trailing, max(geo.safeAreaInsets.trailing, 18))
                            .padding(.vertical, 10)
                        }
                        .ignoresSafeArea(edges: .horizontal)
                        .onPreferenceChange(SlotFramePreferenceKey.self) { frames in
                            store.cardFrames = frames
                        }
                        .onChange(of: store.focusIndex) { _, newIdx in
                            if let i = newIdx, i < items.count {
                                withAnimation(.easeOut(duration: 0.18)) {
                                    proxy.scrollTo(items[i].id, anchor: .center)
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, max(geo.safeAreaInsets.bottom, 10))
            }
        }
        .onAppear {
            store.reload()
            store.startGamepad(initialFocus: openedByGamepad, dismiss: dismiss)
        }
        .onDisappear {
            store.stopGamepad()
        }
    }
}

private weak var g_ss_presented_vc: UIViewController?

private func presentSaveStates(on vc: UIViewController, title: String, byGamepad: Bool) {
    if vc.presentedViewController != nil { return }
    weak var presentedRef: UIViewController?
    let root = DmSaveStatesView(gameTitle: title, openedByGamepad: byGamepad) {
        presentedRef?.dismiss(animated: true)
    }
    let hosting = UIHostingController(rootView: root)
    hosting.modalPresentationStyle = .overFullScreen
    hosting.modalTransitionStyle = .crossDissolve
    hosting.view.backgroundColor = .clear
    presentedRef = hosting
    g_ss_presented_vc = hosting
    vc.present(hosting, animated: true)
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
        if let active = g_ss_presented_vc, active.presentingViewController != nil {
            active.dismiss(animated: true)
            g_ss_presented_vc = nil
        } else {
            presentSaveStates(on: vc, title: title, byGamepad: true)
        }
    }
}
