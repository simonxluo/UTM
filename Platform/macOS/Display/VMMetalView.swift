//
// Copyright © 2020 osy. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Carbon.HIToolbox

class VMMetalView: MTKView {
    weak var inputDelegate: VMMetalViewInputDelegate?
    private var wholeTrackingArea: NSTrackingArea?
    private var lastModifiers = NSEvent.ModifierFlags()
    private var lastKeyDown: Int?
    private(set) var isMouseCaptured = false
    private(set) var isFirstResponder = false
    private(set) var isMouseInWindow = false
    private var hidesHostCursor = false
    #if UTM_SPICE_HOST_CURSOR
    private weak var guestCursor: CSCursor?
    private var cursorObservation: NSKeyValueObservation?
    private var pointsPerPixel: CGFloat = 1
    private var nativeShape: NSCursor?
    private var presentedCursor: NSCursor?
    #endif
    private var controlTaps = ControlTaps()
    private var cursorRing: CALayer?
    private var endCursorReveal: DispatchWorkItem?
    @Setting("HandleInitialClick") private var isHandleInitialClick: Bool = false
    @Setting("IsCtrlCmdSwapped") private var isCtrlCmdSwapped = false
    @Setting("IsCmdOptSwapped") private var isCmdOptSwapped = false
    @Setting("IsISOKeySwapped") private var isISOKeySwapped = false
    @Setting("IsCapsLockKey") private var isCapsLockKey: Bool = false

    private enum ModifierKeySwap {
        case none
        case ctrlCmd
        case cmdOpt
    }

    private var modifierKeySwap: ModifierKeySwap {
        if isCtrlCmdSwapped {
            return .ctrlCmd
        } else if isCmdOptSwapped {
            return .cmdOpt
        } else {
            return .none
        }
    }

    /// On ISO keyboards we have to switch `kVK_ISO_Section` and `kVK_ANSI_Grave`
    /// from: https://chromium.googlesource.com/chromium/src/+/lkgr/ui/events/keycodes/keyboard_code_conversion_mac.mm
    private func convertToCurrentLayout(for keycode: Int) -> Int {
        guard !isISOKeySwapped && KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO else {
            return keycode
        }
        switch keycode {
        case kVK_ISO_Section:
            return kVK_ANSI_Grave
        case kVK_ANSI_Grave:
            return kVK_ISO_Section
        default:
            return keycode
        }
    }
    
    /// Returns the scan code for the key code in the `event`, or `0` if scan code is unknown.
    private func getScanCodeForEvent(_ event: NSEvent) -> Int {
        if event.type == .keyDown || event.type == .keyUp {
            let keycode = convertToCurrentLayout(for: Int(event.keyCode))
            if keycode == CapsLockRemapper.hostKeyCode && CapsLockRemapper.shared.isActive {
                return Int(KeyCodeMap.keyCodeToScanCodes[kVK_CapsLock]!.down)
            }
            /// see KeyCodeMap file for explaination why the .down scan code is used for both key down and up
            return Int(KeyCodeMap.keyCodeToScanCodes[keycode]?.down ?? 0)
        } else {
            return 0
        }
    }
    
    override var acceptsFirstResponder: Bool { true }
    
    override func becomeFirstResponder() -> Bool {
        isFirstResponder = true
        updateHostCursor()
        return super.becomeFirstResponder()
    }
    
    override func resignFirstResponder() -> Bool {
        isFirstResponder = false
        revealHostCursor()
        if let lastKeyDown = lastKeyDown {
            inputDelegate?.keyUp(scanCode: lastKeyDown)
            self.lastKeyDown = nil
        }
        if lastModifiers.containsSpecialKeys {
            sendModifiers(lastModifiers, press: false)
            lastModifiers = []
        }
        return super.resignFirstResponder()
    }
    
    override func updateTrackingAreas() {
        let trackingArea = NSTrackingArea(rect: CGRect(origin: .zero, size: frame.size), options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
        logger.debug("update tracking area: \(trackingArea.rect)")
        if let oldTrackingArea = wholeTrackingArea {
            logger.debug("remove old tracking area: \(oldTrackingArea.rect)")
            removeTrackingArea(oldTrackingArea)
            if !isMouseCaptured {
                setHostCursorHidden(false)
            }
        }
        wholeTrackingArea = trackingArea
        addTrackingArea(trackingArea)
        super.updateTrackingAreas()
    }
    
    override func mouseEntered(with event: NSEvent) {
        logger.debug("mouse entered (first responder: \(isFirstResponder))")
        isMouseInWindow = true
        updateHostCursor()
    }
    
    override func mouseExited(with event: NSEvent) {
        logger.debug("mouse exited")
        isMouseInWindow = false
        cancelCursorReveal()
        updateHostCursor()
    }
    
    override func mouseDown(with event: NSEvent) {
        logger.trace("mouse down: \(event.buttonNumber)")
        sendAbsolutePosition(for: event)
        inputDelegate?.mouseDown(button: .left, mask: NSEvent.pressedMouseButtons.inputButtons())
    }
    
    override func rightMouseDown(with event: NSEvent) {
        logger.trace("right mouse down: \(event.buttonNumber)")
        sendAbsolutePosition(for: event)
        inputDelegate?.mouseDown(button: .right, mask: NSEvent.pressedMouseButtons.inputButtons())
    }
    
    override func otherMouseDown(with event: NSEvent) {
        logger.trace("other mouse down: \(event.buttonNumber)")
        sendAbsolutePosition(for: event)
        switch event.buttonNumber {
        case 2: inputDelegate?.mouseDown(button: .middle, mask: NSEvent.pressedMouseButtons.inputButtons())
        case 3: inputDelegate?.mouseDown(button: .side, mask: NSEvent.pressedMouseButtons.inputButtons())
        case 4: inputDelegate?.mouseDown(button: .extra, mask: NSEvent.pressedMouseButtons.inputButtons())
        default: break
        }
    }
    
    override func mouseUp(with event: NSEvent) {
        logger.trace("mouse up: \(event.buttonNumber)")
        inputDelegate?.mouseUp(button: .left, mask: NSEvent.pressedMouseButtons.inputButtons())
    }
    
    override func rightMouseUp(with event: NSEvent) {
        logger.trace("right mouse up: \(event.buttonNumber)")
        inputDelegate?.mouseUp(button: .right, mask: NSEvent.pressedMouseButtons.inputButtons())
    }
    
    override func otherMouseUp(with event: NSEvent) {
        logger.trace("other mouse up: \(event.buttonNumber)")
        switch event.buttonNumber {
        case 2: inputDelegate?.mouseUp(button: .middle, mask: NSEvent.pressedMouseButtons.inputButtons())
        case 3: inputDelegate?.mouseUp(button: .side, mask: NSEvent.pressedMouseButtons.inputButtons())
        case 4: inputDelegate?.mouseUp(button: .extra, mask: NSEvent.pressedMouseButtons.inputButtons())
        default: break
        }
    }
    
    override func keyDown(with event: NSEvent) {
        controlTaps = ControlTaps()
        // Repeats are forwarded as more key presses, the way a real keyboard's typematic
        // repeat does: QEMU's PS/2 keyboard does not repeat by itself, and USB/virtio
        // keyboards ignore a press of a key that is already down.
        logger.trace("key down: \(event.keyCode) repeat: \(event.isARepeat)")
        if !event.isARepeat && event.modifierFlags.contains(.numericPad) {
            inputDelegate?.didUseNumericPad()
        }
        lastKeyDown = getScanCodeForEvent(event)
        inputDelegate?.keyDown(scanCode: lastKeyDown!)
    }
    
    override func keyUp(with event: NSEvent) {
        logger.trace("key up: \(event.keyCode)")
        lastKeyDown = nil
        inputDelegate?.keyUp(scanCode: getScanCodeForEvent(event))
    }
    
    override func flagsChanged(with event: NSEvent) {
        let modifiers = event.modifierFlags
        logger.trace("modifers: \(modifiers)")
        if !isMouseCaptured && hasCursorFocus && isMouseInWindow && lastKeyDown == nil && NSEvent.pressedMouseButtons == 0 {
            if controlTaps.update(from: lastModifiers, to: modifiers, at: event.timestamp, interval: NSEvent.doubleClickInterval) {
                revealHostCursor(temporarily: true)
            }
        } else {
            controlTaps = ControlTaps()
        }
        if let shouldUseCmdOptForCapture = inputDelegate?.shouldUseCmdOptForCapture {
            let captureKeyPressed: Bool
            if shouldUseCmdOptForCapture {
                captureKeyPressed = modifiers.isSuperset(of: [.command, .option])
            } else {
                captureKeyPressed = modifiers.isSuperset(of: [.control, .option])
            }
            if captureKeyPressed {
                if isMouseCaptured {
                    inputDelegate!.releaseMouse()
                } else {
                    inputDelegate!.captureMouse()
                }
            }
        }
        sendModifiers(lastModifiers.subtracting(modifiers), press: false)
        sendModifiers(modifiers.subtracting(lastModifiers), press: true)
        inputDelegate?.syncCapsLock(with: modifiers)
        lastModifiers = modifiers
        if !isMouseCaptured {
            super.flagsChanged(with: event)
        }
    }
    
    private func sendModifiers(_ modifier: NSEvent.ModifierFlags, press: Bool) {
        if modifier.contains(.capsLock) {
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[kVK_CapsLock]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
        if !modifier.isDisjoint(with: [.command, .leftCommand, .rightCommand]) {
            let vk = modifier.contains(.rightCommand) ? kVK_RightCommand : kVK_Command
            let vkSwapped: Int
            switch modifierKeySwap {
            case .ctrlCmd:
                vkSwapped = modifier.contains(.rightCommand) ? kVK_RightControl : kVK_Control
            case .cmdOpt:
                vkSwapped = modifier.contains(.rightCommand) ? kVK_RightOption : kVK_Option
            case .none:
                vkSwapped = vk
            }
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[vkSwapped]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
        if !modifier.isDisjoint(with: [.control, .leftControl, .rightControl]) {
            let vk = modifier.contains(.rightControl) ? kVK_RightControl : kVK_Control
            let vkSwapped = modifier.contains(.rightCommand) ? kVK_RightCommand : kVK_Command
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[isCtrlCmdSwapped ? vkSwapped : vk]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
        if modifier.contains(.function) {
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[kVK_Function]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
        if !modifier.isDisjoint(with: [.option, .leftOption, .rightOption]) {
            let vk = modifier.contains(.rightOption) ? kVK_RightOption : kVK_Option
            let vkSwapped: Int
            if modifierKeySwap == .cmdOpt {
                vkSwapped = modifier.contains(.rightOption) ? kVK_RightCommand : kVK_Command
            } else {
                vkSwapped = vk
            }
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[vkSwapped]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
        if !modifier.isDisjoint(with: [.shift, .leftShift, .rightShift]) {
            let vk = modifier.contains(.rightShift) ? kVK_RightShift : kVK_Shift
            let sc = Int(KeyCodeMap.keyCodeToScanCodes[vk]!.down)
            if press {
                inputDelegate?.keyDown(scanCode: sc)
            } else {
                inputDelegate?.keyUp(scanCode: sc)
            }
        }
    }
    
    override func mouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }
    
    override func rightMouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }
    
    override func otherMouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }
    
    override func mouseMoved(with event: NSEvent) {
        logger.trace("mouse moved: \(event.deltaX), \(event.deltaY)")
        if isMouseCaptured {
            inputDelegate?.mouseMove(relativePoint: CGPoint(x: event.deltaX, y: -event.deltaY),
                                     buttonMask: NSEvent.pressedMouseButtons.inputButtons())
        } else {
            if !hidesHostCursor && endCursorReveal == nil {
                updateHostCursor()
            }
            sendAbsolutePosition(for: event)
        }
    }
    
    override func scrollWheel(with event: NSEvent) {
        controlTaps = ControlTaps()
        guard event.deltaY != 0 else { return }
        logger.trace("scroll: \(event.deltaY)")
        inputDelegate?.mouseScroll(dy: event.deltaY,
                                   buttonMask: NSEvent.pressedMouseButtons.inputButtons())
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        guard isHandleInitialClick && !isMouseCaptured else {
            return false
        }
        if let event = event {
            sendAbsolutePosition(for: event)
        }
        return true
    }

    /// Moves the guest cursor to where the event happened.
    ///
    /// A button press is not always preceded by a move to its location (a click posted by another process, a
    /// tap on a touch display), so the guest would otherwise click wherever its cursor was left.
    /// The button that a mouse down event is about to press is not reported as held yet. The guest would
    /// otherwise see it pressed before the move, and released again by the next move without it.
    /// - Parameter event: Mouse event to take the location from
    private func sendAbsolutePosition(for event: NSEvent) {
        guard !isMouseCaptured else {
            return
        }
        var buttons = NSEvent.pressedMouseButtons.inputButtons()
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            controlTaps = ControlTaps()
            buttons.subtract((1 << event.buttonNumber).inputButtons())
        default:
            break
        }
        let converted = convert(event.locationInWindow, from: nil)
        if cursorRing != nil {
            showCursorRing(at: converted)
        }
        inputDelegate?.mouseMove(absolutePoint: converted, buttonMask: buttons)
    }
}

extension VMMetalView {
    // AppKit and Quartz share the primary display's origin in X. Quartz counts
    // Y down from its top edge, even if the window is on a different display.
    static func capturePosition(for screenPoint: CGPoint, primaryScreen: CGRect?) -> CGPoint? {
        guard let primaryScreen = primaryScreen, !primaryScreen.isEmpty else { return nil }
        return CGPoint(x: screenPoint.x, y: primaryScreen.maxY - screenPoint.y)
    }

    private var screenCenter: CGPoint? {
        guard let window = window, window.screen != nil, !bounds.isEmpty else { return nil }
        let centerView = CGPoint(x: bounds.midX, y: bounds.midY)
        let centerWindow = convert(centerView, to: nil)
        return Self.capturePosition(for: window.convertPoint(toScreen: centerWindow), primaryScreen: NSScreen.screens.first?.frame)
    }
    
    func captureMouse() {
        clearGuestCursor()
        logger.trace("capture cursor")
        CGAssociateMouseAndMouseCursorPosition(0)
        if let center = screenCenter {
            CGWarpMouseCursorPosition(center)
        }
        isMouseCaptured = true
        cancelCursorReveal()
        setHostCursorHidden(true)
        CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), .disable)
        if isCapsLockKey {
            CapsLockRemapper.shared.apply()
        }
    }
    
    func releaseMouse() {
        logger.trace("release cursor")
        CGAssociateMouseAndMouseCursorPosition(1)
        let wasCaptured = isMouseCaptured
        isMouseCaptured = false
        revealHostCursor(temporarily: wasCaptured && hasCursorFocus)
        CGSSetGlobalHotKeyOperatingMode(CGSMainConnectionID(), .enable)
        if CapsLockRemapper.shared.isActive {
            // the physical release can arrive after the remap is gone, so never leave the guest holding Caps Lock
            inputDelegate?.keyUp(scanCode: Int(KeyCodeMap.keyCodeToScanCodes[kVK_CapsLock]!.down))
            CapsLockRemapper.shared.restore()
        }
    }
}

extension VMMetalView: NSAccessibilityGroup {
    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }
    
    override func accessibilityRoleDescription() -> String? {
        NSLocalizedString("Capture Input", comment: "VMMetalView")
    }
    
    override func accessibilityLabel() -> String? {
        NSLocalizedString("Virtual Machine", comment: "VMMetalView")
    }
    
    override func accessibilityHelp() -> String? {
        NSLocalizedString("To capture input or to release the capture, press Command and Option at the same time.", comment: "VMMetalView")
    }
    
    override func isAccessibilityElement() -> Bool {
        true
    }
    
    override func isAccessibilityEnabled() -> Bool {
        true
    }
}

extension VMMetalView {
    // Recognize complete taps without consuming the guest's key events.
    struct ControlTaps {
        private var pressedAt: TimeInterval?
        private var firstTapAt: TimeInterval?

        mutating func update(from previous: NSEvent.ModifierFlags, to current: NSEvent.ModifierFlags,
                             at time: TimeInterval, interval: TimeInterval) -> Bool {
            let keys: NSEvent.ModifierFlags = [.control, .option, .command, .shift, .function]
            let before = previous.intersection(keys)
            let after = current.intersection(keys)
            if before.isEmpty && after == .control {
                pressedAt = time
            } else if before == .control && after.isEmpty, let start = pressedAt, time - start <= interval {
                pressedAt = nil
                if let first = firstTapAt, time - first <= interval {
                    firstTapAt = nil
                    return true
                }
                firstTapAt = time
            } else {
                self = ControlTaps()
            }
            return false
        }
    }

    private var hasCursorFocus: Bool {
        isFirstResponder && window?.isKeyWindow == true && !isHiddenOrHasHiddenAncestor
    }

    static func shouldHideHostCursor(focused: Bool, inside: Bool, captured: Bool, locating: Bool) -> Bool {
        focused && (captured || (inside && !locating))
    }

    #if UTM_SPICE_HOST_CURSOR
    /// Only the shape comes from SPICE. AppKit tracks the pointer independently of the guest framebuffer.
    func trackGuestCursor(_ cursor: CSCursor?, scale: CGFloat) {
        if cursor !== guestCursor || (cursor == nil && cursorObservation != nil) {
            clearGuestCursor()
            guard let cursor = cursor else { return }
            guestCursor = cursor
            cursorObservation = cursor.observe(\.hostCursor, options: [.new]) { [weak self] source, _ in
                DispatchQueue.main.async { [weak self, weak source] in
                    guard let self = self, let source = source, self.guestCursor === source else { return }
                    self.refreshCursorShape()
                }
            }
            cursor.hostCursorEnabled = true
        } else if scale == pointsPerPixel || cursor == nil {
            return
        }
        pointsPerPixel = scale
        refreshCursorShape()
    }

    private func refreshCursorShape() {
        nativeShape = guestCursor?.hostCursor.flatMap { Self.scaledCursor($0, scale: pointsPerPixel) }
        updateHostCursor()
    }

    static func scaledCursor(_ source: NSCursor, scale: CGFloat) -> NSCursor? {
        let original = source.image.size
        let size = NSSize(width: original.width * scale, height: original.height * scale)
        guard scale.isFinite, size.width >= 1, size.height >= 1, size.width <= 256, size.height <= 256 else {
            return nil
        }
        if scale == 1 { return source }
        guard let image = source.image.copy() as? NSImage else { return nil }
        image.size = size
        let point = NSPoint(x: source.hotSpot.x * scale, y: source.hotSpot.y * scale)
        return NSCursor(image: image, hotSpot: point)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let cursor = presentedCursor {
            addCursorRect(visibleRect, cursor: cursor)
        }
    }

    private func presentGuestCursor(_ cursor: NSCursor?) {
        guard presentedCursor !== cursor else { return }
        presentedCursor = cursor
        guestCursor?.isInhibited = cursor != nil
        window?.invalidateCursorRects(for: self)
        if let cursor = cursor {
            cursor.set()
        } else if window?.isKeyWindow == true && isMouseInWindow {
            NSCursor.arrow.set()
        }
    }
    #endif

    func clearGuestCursor() {
        #if UTM_SPICE_HOST_CURSOR
        cursorObservation?.invalidate()
        cursorObservation = nil
        presentGuestCursor(nil)
        guestCursor?.hostCursorEnabled = false
        guestCursor = nil
        nativeShape = nil
        #endif
    }

    private func updateHostCursor() {
        #if UTM_SPICE_HOST_CURSOR
        if let shape = nativeShape, guestCursor != nil, hasCursorFocus, isMouseInWindow,
           !isMouseCaptured, endCursorReveal == nil {
            setHostCursorHidden(false)
            presentGuestCursor(shape)
            return
        }
        presentGuestCursor(nil)
        #endif
        setHostCursorHidden(Self.shouldHideHostCursor(focused: hasCursorFocus, inside: isMouseInWindow,
                                                      captured: isMouseCaptured, locating: endCursorReveal != nil))
    }

    // Balance only this view's hide calls when another VM window takes focus.
    private func setHostCursorHidden(_ hidden: Bool) {
        guard hidesHostCursor != hidden else { return }
        hidesHostCursor = hidden
        if hidden {
            NSCursor.hide()
        } else {
            NSCursor.unhide()
        }
    }

    // A layer above the Metal drawable stays visible even if the guest hides its
    // pointer. Keep clicks on the view and avoid animating behind the mouse.
    func showCursorRing(at point: CGPoint) {
        guard let layer = layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if cursorRing == nil {
            let ring = CALayer()
            ring.bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
            ring.cornerRadius = 22
            ring.borderWidth = 5
            ring.borderColor = NSColor.black.cgColor
            let highlight = CALayer()
            highlight.frame = ring.bounds.insetBy(dx: 1, dy: 1)
            highlight.cornerRadius = 21
            highlight.borderWidth = 3
            highlight.borderColor = NSColor.yellow.cgColor
            ring.addSublayer(highlight)
            layer.addSublayer(ring)
            cursorRing = ring
        }
        cursorRing?.position = convertToLayer(point)
    }

    private func cancelCursorReveal() {
        cursorRing?.removeFromSuperlayer()
        cursorRing = nil
        controlTaps = ControlTaps()
        endCursorReveal?.cancel()
        endCursorReveal = nil
    }

    private func revealHostCursor(temporarily: Bool = false) {
        cancelCursorReveal()
        clearGuestCursor()
        setHostCursorHidden(false)
        guard temporarily, let window = window else { return }
        showCursorRing(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
        let end = DispatchWorkItem { [weak self] in
            self?.cancelCursorReveal()
            self?.updateHostCursor()
        }
        endCursorReveal = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: end)
    }
}

private extension NSEvent.ModifierFlags {
    var containsSpecialKeys: Bool {
        !self.isDisjoint(with: [.capsLock, .command, .control, .function, .option, .shift])
    }
}

private extension Int {
    func inputButtons() -> CSInputButton {
        var pressed = CSInputButton()
        if self & (1 << 0) != 0 {
            pressed.formUnion(.left)
        }
        if self & (1 << 1) != 0 {
            pressed.formUnion(.right)
        }
        if self & (1 << 2) != 0 {
            pressed.formUnion(.middle)
        }
        if self & (1 << 3) != 0 {
            pressed.formUnion(.side)
        }
        if self & (1 << 4) != 0 {
            pressed.formUnion(.extra)
        }
        return pressed
    }
}

private extension NSEvent.ModifierFlags {
    static var leftCommand: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x8)
    }
    
    static var rightCommand: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x10)
    }
    
    static var leftControl: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x1)
    }
    
    static var rightControl: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x2000)
    }
    
    static var leftOption: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x20)
    }
    
    static var rightOption: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x40)
    }
    
    static var leftShift: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x2)
    }
    
    static var rightShift: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: 0x4)
    }
}
