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

import CocoaSpiceRenderer
import Carbon.HIToolbox
import SwiftUI

class VMDisplayQemuMetalWindowController: VMDisplayQemuWindowController {
    var metalView: VMMetalView!
    var renderer: CSMetalRenderer!

    private var vmDisplay: CSDisplay? {
        didSet {
            if oldValue !== vmDisplay { metalView?.clearGuestCursor() }
            if let renderer = renderer {
                oldValue?.removeRenderer(renderer)
                vmDisplay?.addRenderer(renderer)
            }
        }
    }
    private var relativeMotion = RelativeMouseMotion()
    private var vmInput: CSInput? {
        didSet {
            relativeMotion = RelativeMouseMotion()
            if oldValue !== vmInput { metalView?.clearGuestCursor() }
        }
    }
    
    private var displaySize: CGSize = .zero
    private var isDynamicResolutionSupported = false
    private var fixedResolution = FixedResolutionRequest()
    private var didRestoreFixedWindow = false
    private var isFullScreen: Bool = false
    private static let minDynamicSize = CGSize(width: 800, height: 600)
    private let resizeDebounceSecs: Double = 1
    private var debounceResize: DispatchWorkItem?
    
    private var localEventMonitor: Any? = nil
    private var globalEventMonitor: Any? = nil
    private var ctrlKeyDown: Bool = false
    private var screenChangedToken: Any?
    private var screenParametersToken: Any?

    private var displayConfig: UTMQemuConfigurationDisplay? {
        vmQemuConfig?.displays[id]
    }

    private var usesFixedResolution: Bool {
        guard let config = displayConfig else { return false }
        return config.isDynamicResolution && config.isFixedResolution
    }

    private var isDisplaySizeDynamic: Bool {
        // Both modes allow the host window to resize independently of the guest.
        displayConfig?.allowsWindowScaling(agentSupported: isDynamicResolutionSupported) == true
    }
    
    override var defaultTitle: String {
        if isSecondary {
            return String.localizedStringWithFormat(NSLocalizedString("%@ (Display %lld)", comment: "VMDisplayMetalWindowController"), vmQemuConfig.information.name, id + 1)
        } else {
            return super.defaultTitle
        }
    }
    
    // MARK: - User preferences
    
    @Setting("NoCursorCaptureAlert") private var isCursorCaptureAlertShown: Bool = false
    @Setting("NoFullscreenCursorCaptureAlert") private var isFullscreenCursorCaptureAlertShown: Bool = false
    @Setting("FullScreenAutoCapture") private var isFullScreenAutoCapture: Bool = false
    @Setting("WindowFocusAutoCapture") private var isWindowFocusAutoCapture: Bool = false
    @Setting("CtrlRightClick") private var isCtrlRightClick: Bool = false
    @Setting("AlternativeCaptureKey") private var isAlternativeCaptureKey: Bool = false
    @Setting("IsCapsLockKey") private var isCapsLockKey: Bool = false
    @Setting("IsNumLockForced") private var isNumLockForced: Bool = false
    @Setting("InvertScroll") private var isInvertScroll: Bool = false
    @Setting("QEMURendererFPSLimit") private var rendererFpsLimit: Int = 0
    
    // MARK: - Init
    
    convenience init(secondaryFromDisplay display: CSDisplay, primary: VMDisplayQemuMetalWindowController, vm: UTMQemuVirtualMachine, id: Int) {
        self.init(vm: vm, id: id)
        self.vmDisplay = display
        self.vmInput = primary.vmInput
        self.isDynamicResolutionSupported = primary.isDynamicResolutionSupported
    }
    
    override func windowDidLoad() {
        metalView = VMMetalView(frame: displayView.bounds)
        metalView.autoresizingMask = [.width, .height]
        metalView.device = MTLCreateSystemDefaultDevice()
        guard let _ = metalView.device else {
            showErrorAlert(NSLocalizedString("Metal is not supported on this device. Cannot render display.", comment: "VMDisplayMetalWindowController"))
            logger.critical("Cannot find system default Metal device.")
            return
        }
        displayView.addSubview(metalView)
        (window as? VMDisplayWindow)?.isCameraHousingAreaAllowed = true
        renderer = CSMetalRenderer.init(metalKitView: metalView)
        guard let renderer = self.renderer else {
            showErrorAlert(NSLocalizedString("Internal error.", comment: "VMDisplayMetalWindowController"))
            logger.critical("Failed to create renderer.")
            return
        }
        updateDisplayRefreshRate()
        renderer.changeUpscaler(displayConfig?.upscalingFilter.metalSamplerMinMagFilter ?? .linear, downscaler: displayConfig?.downscalingFilter.metalSamplerMinMagFilter ?? .linear)
        vmDisplay?.addRenderer(renderer) // can be nil if primary
        metalView.delegate = renderer
        metalView.inputDelegate = self

        screenChangedToken = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] _ in
            // update minSize when we change screens
            if let self = self,
               let window = window,
               displaySize != .zero,
               !isDisplaySizeDynamic {
                window.contentMinSize = contentMinSize(in: window, for: displaySize)
            }
        }
        screenParametersToken = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.updateDisplayRefreshRate()
        }

        if usesFixedResolution {
            prepareFixedDisplay()
        } else if isSecondary && isDisplaySizeDynamic, let window = window {
            restoreDynamicResolution(for: window)
        }

        super.windowDidLoad()
    }
    
    override func windowWillClose(_ notification: Notification) {
        cancelPendingResize()
        vmDisplay?.removeRenderer(renderer!)
        stopAllCapture()
        if let screenChangedToken = screenChangedToken {
            NotificationCenter.default.removeObserver(screenChangedToken)
        }
        screenChangedToken = nil
        if let screenParametersToken = screenParametersToken {
            NotificationCenter.default.removeObserver(screenParametersToken)
        }
        screenParametersToken = nil
        super.windowWillClose(notification)
    }
    
    override func enterLive() {
        metalView.isHidden = false
        screenshotView.isHidden = true
        if vmQemuConfig!.sharing.hasClipboardSharing {
            UTMPasteboard.general.requestPollingMode(forHashable: self) // start clipboard polling
        }
        // monitor Cmd+Q and Cmd+W and capture them if needed
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            if let self = self, !self.handleCaptureKeys(for: event) {
                return event
            } else {
                return nil
            }
        }
        // monitor caps lock
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            if let self = self {
                // sync caps lock while window is outside focus
                self.syncCapsLock(with: event.modifierFlags)
            }
        }
        // resize if we already have a vmDisplay
        if let vmDisplay = vmDisplay {
            displaySizeDidChange(size: vmDisplay.displaySize)
        }
        super.enterLive()
        setControl(.resize, isEnabled: false) // disable item
        if isWindowFocusAutoCapture {
            captureMouse()
        }
    }
    
    override func enterSuspended(isBusy busy: Bool) {
        metalView.clearGuestCursor()
        cancelPendingResize()
        if !busy {
            metalView.isHidden = true
            screenshotView.image = vm.screenshot?.image
            screenshotView.isHidden = false
        }
        if vm.state == .stopped {
            vmDisplay = nil
            vmInput = nil
            displaySize = .zero
            fixedResolution = FixedResolutionRequest()
            didRestoreFixedWindow = false
            isDynamicResolutionSupported = false
        }
        stopAllCapture()
        super.enterSuspended(isBusy: busy)
    }

    override func virtualMachineDisplayRefreshRate(_ vm: any UTMVirtualMachine) -> Int? {
        updateDisplayRefreshRate()
    }

    /// QEMU reads the rate at startup. Subsequent screen changes affect only the host view.
    @discardableResult private func updateDisplayRefreshRate() -> Int? {
        let maximum = (window?.screen ?? NSScreen.main)?.maximumFramesPerSecond ?? 0
        let fps = Self.preferredFrameRate(screenMaximum: maximum, limit: rendererFpsLimit)
        if let fps = fps, metalView?.preferredFramesPerSecond != fps {
            metalView?.preferredFramesPerSecond = fps
        }
        return fps
    }

    static func preferredFrameRate(screenMaximum: Int, limit: Int) -> Int? {
        if limit > 0 {
            return screenMaximum > 0 ? min(limit, screenMaximum) : limit
        }
        return screenMaximum > 0 ? screenMaximum : nil
    }

    private func stopAllCapture() {
        if vmQemuConfig!.sharing.hasClipboardSharing {
            UTMPasteboard.general.releasePollingMode(forHashable: self) // stop clipboard polling
        }
        if let localEventMonitor = self.localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let globalEventMonitor = globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
        releaseMouse()
    }

    override func captureMouseButtonPressed(_ sender: Any) {
        captureMouse()
    }
}

// MARK: - SPICE IO
extension VMDisplayQemuMetalWindowController {
    override func spiceDidCreateInput(_ input: CSInput) {
        if vmInput == nil {
            vmInput = input
        }
        super.spiceDidCreateInput(input)
    }
    
    override func spiceDidDestroyInput(_ input: CSInput) {
        if vmInput == input {
            vmInput = nil
        }
        super.spiceDidDestroyInput(input)
    }
    
    override func spiceDidCreateDisplay(_ display: CSDisplay) {
        if !isSecondary && vmDisplay == nil && display.isPrimaryDisplay {
            vmDisplay = display
            displaySizeDidChange(size: display.displaySize)
            if usesFixedResolution {
                prepareFixedDisplay()
            } else if isFullScreen, let window = window {
                scheduleDynamicResize(for: window)
            }
        } else {
            super.spiceDidCreateDisplay(display)
        }
    }
    
    override func spiceDidDestroyDisplay(_ display: CSDisplay) {
        if vmDisplay == display {
            cancelPendingResize()
            if isSecondary {
                DispatchQueue.main.async {
                    self.close()
                }
            } else {
                vmDisplay = nil
            }
        } else {
            super.spiceDidDestroyDisplay(display)
        }
    }
    
    override func spiceDidUpdateDisplay(_ display: CSDisplay) {
        if vmDisplay == display {
            if display.displaySize != self.displaySize {
                displaySizeDidChange(size: display.displaySize)
                if usesFixedResolution {
                    prepareFixedDisplay()
                }
            }
        } else {
            super.spiceDidUpdateDisplay(display)
        }
    }
    
    override func spiceDynamicResolutionSupportDidChange(_ supported: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.spiceDynamicResolutionSupportDidChange(supported)
            }
            return
        }
        let changed = isDynamicResolutionSupported != supported
        isDynamicResolutionSupported = supported
        guard displayConfig?.isDynamicResolution == true else {
            super.spiceDynamicResolutionSupportDidChange(supported)
            return
        }
        if usesFixedResolution {
            prepareFixedDisplay()
        } else if changed {
            cancelPendingResize()
            displaySizeDidChange(size: displaySize, shouldSaveResolution: false)
            DispatchQueue.main.async {
                if supported, self.isDisplaySizeDynamic, let window = self.window {
                    self.restoreDynamicResolution(for: window)
                }
            }
        }
        super.spiceDynamicResolutionSupportDidChange(supported)
    }
}
    
// MARK: - Screen management
extension VMDisplayQemuMetalWindowController {
    fileprivate func displaySizeDidChange(size: CGSize, shouldSaveResolution: Bool = true) {
        guard size != .zero else {
            logger.debug("Ignoring zero size display")
            return
        }
        // An update queued before a transition can run after the window has left full screen.
        let fromFullScreen = isDisplaySizeDynamic && (isFullScreen || window?.styleMask.contains(.fullScreen) == true)
        let saveWindowSize = isDisplaySizeDynamic && shouldSaveResolution
        DispatchQueue.main.async {
            logger.debug("resizing to: (\(size.width), \(size.height))")
            guard let window = self.window else {
                logger.debug("Invalid window, ignoring size change")
                return
            }
            self.displaySize = size
            // the flag is only set once the transition to full screen is over, until then the window must not be resized
            let fullScreen = fromFullScreen || self.isFullScreen || window.styleMask.contains(.fullScreen)
            if fullScreen || self.usesFixedResolution || (self.isDisplaySizeDynamic && window.inLiveResize) {
                _ = self.updateHostScaling(for: window, frameSize: window.frame.size)
            } else {
                self.updateHostFrame(forGuestResolution: size)
            }
            if saveWindowSize && !fullScreen && !self.usesFixedResolution {
                self.saveDynamicResolution()
            }
        }
    }
    
    func windowDidChangeScreen(_ notification: Notification) {
        logger.debug("screen changed")
        updateDisplayRefreshRate()
        if isDisplaySizeDynamic, isFullScreen || usesFixedResolution, let window = window {
            scheduleDynamicResize(for: window)
        } else if let vmDisplay = self.vmDisplay {
            displaySizeDidChange(size: vmDisplay.displaySize)
        }
    }

    private func contentMinSize(in window: NSWindow, for displaySize: CGSize) -> CGSize {
        let pixelsPerPoint = displayConfig!.isNativeResolution ? window.backingScaleFactor : 1
        let limit = window.screen.map { window.contentRect(forFrameRect: $0.visibleFrame).size }
        return Self.minimumContentSize(for: displaySize, dynamic: false, pixelsPerPoint: pixelsPerPoint, limit: limit)
    }

    static func minimumContentSize(for displaySize: CGSize, dynamic: Bool, pixelsPerPoint: CGFloat, limit: CGSize?) -> CGSize {
        // Both minimums are in guest pixels. AppKit constrains window content in points.
        let pixels = dynamic ? minDynamicSize : displaySize
        let minimum = CGSize(width: pixels.width / pixelsPerPoint, height: pixels.height / pixelsPerPoint)
        guard let limit = limit, limit.width > 0, limit.height > 0 else {
            return minimum
        }
        if dynamic {
            return CGSize(width: min(minimum.width, limit.width), height: min(minimum.height, limit.height))
        }
        let scale = min(limit.width / minimum.width, limit.height / minimum.height, 1)
        return CGSize(width: minimum.width * scale, height: minimum.height * scale)
    }

    static func dynamicWindowFrame(_ proposed: CGRect, visibleFrame: CGRect?, decorationSize: CGSize) -> CGRect {
        guard let screen = visibleFrame,
              proposed.width > screen.width || proposed.height > screen.height,
              screen.width > decorationSize.width, screen.height > decorationSize.height,
              proposed.width > decorationSize.width, proposed.height > decorationSize.height else {
            return proposed
        }
        let width = proposed.width - decorationSize.width
        let height = proposed.height - decorationSize.height
        let scale = min((screen.width - decorationSize.width) / width, (screen.height - decorationSize.height) / height)
        let frameWidth = min(screen.width, ceil(width * scale) + decorationSize.width)
        let frameHeight = min(screen.height, ceil(height * scale) + decorationSize.height)
        return CGRect(x: max(screen.minX, min(proposed.minX, screen.maxX - frameWidth)),
                      y: max(screen.minY, min(proposed.maxY, screen.maxY) - frameHeight),
                      width: frameWidth,
                      height: frameHeight)
    }

    fileprivate func updateHostFrame(forGuestResolution size: CGSize) {
        guard let window = window, vmDisplay != nil else { return }
        let currentScreenScale = window.screen?.backingScaleFactor ?? 1.0
        let nativeScale = displayConfig!.isNativeResolution ? 1.0 : currentScreenScale
        // change optional scale if needed
        if isDisplaySizeDynamic || (!displayConfig!.isNativeResolution && renderer.viewportScale < currentScreenScale) {
            renderer.viewportScale = nativeScale
        }
        let fullContentWidth = size.width * renderer.viewportScale / currentScreenScale
        let fullContentHeight = size.height * renderer.viewportScale / currentScreenScale
        let contentRect = CGRect(x: window.frame.origin.x,
                                 y: 0,
                                 width: ceil(fullContentWidth),
                                 height: ceil(fullContentHeight))
        var windowRect = window.frameRect(forContentRect: contentRect)
        windowRect.origin.y = window.frame.origin.y + window.frame.height - windowRect.height
        if isDisplaySizeDynamic {
            let frame = Self.dynamicWindowFrame(windowRect, visibleFrame: window.screen?.visibleFrame,
                                                decorationSize: window.frameRect(forContentRect: .zero).size)
            let needsScaling = frame.size != windowRect.size
            let limit = needsScaling ? window.contentRect(forFrameRect: frame).size : nil
            window.contentMinSize = Self.minimumContentSize(for: size, dynamic: true, pixelsPerPoint: currentScreenScale / nativeScale, limit: limit)
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            window.setFrame(frame, display: false, animate: false)
            if needsScaling {
                // Scale the guest image without sending the smaller window size back through SPICE.
                cancelPendingResize()
                _ = updateHostScaling(for: window, frameSize: window.frame.size)
            }
        } else {
            window.contentMinSize = contentMinSize(in: window, for: size)
            window.contentAspectRatio = size
            window.setFrame(windowRect, display: false, animate: true)
        }
    }
    
    static func fittedScale(for guestSize: CGSize, contentSize: CGSize, backingScale: CGFloat) -> CGFloat? {
        guard guestSize.width > 0, guestSize.height > 0, contentSize.width > 0, contentSize.height > 0, backingScale > 0 else {
            return nil
        }
        return min(contentSize.width / guestSize.width, contentSize.height / guestSize.height) * backingScale
    }

    fileprivate func updateHostScaling(for window: NSWindow, frameSize: NSSize) -> NSSize {
        guard vmDisplay != nil else { return frameSize }
        let currentScreenScale = window.backingScaleFactor
        let targetContentSize = isDisplaySizeDynamic ? metalView.bounds.size :
            window.contentRect(forFrameRect: CGRect(origin: .zero, size: frameSize)).size
        guard let targetScale = Self.fittedScale(for: displaySize, contentSize: targetContentSize, backingScale: currentScreenScale) else {
            return frameSize
        }
        let scaledSize = CGSize(width: displaySize.width * targetScale / currentScreenScale, height: displaySize.height * targetScale / currentScreenScale)
        let targetFrameSize = window.frameRect(forContentRect: CGRect(origin: .zero, size: scaledSize)).size
        renderer.viewportScale = targetScale
        logger.debug("changed scale \(targetScale)")
        return targetFrameSize
    }
    
    struct FixedResolutionRequest {
        private var attempted = false

        mutating func target(agentReady: Bool, current: CGSize) -> CGSize? {
            guard agentReady, !attempted, current.width > 0, current.height > 0 else { return nil }
            // Consume the request even if the current mode matches or the guest rejects it.
            // Later guest applications are free to select their own resolution.
            attempted = true
            let target = CGSize(width: 1920, height: 1200)
            return current == target ? nil : target
        }
    }

    private func prepareFixedDisplay() {
        guard let vmDisplay = vmDisplay, let window = window else { return }
        if !didRestoreFixedWindow {
            didRestoreFixedWindow = true
            let pixelsPerPoint = displayConfig!.isNativeResolution ? window.backingScaleFactor : 1
            window.contentMinSize = Self.minimumContentSize(for: displaySize, dynamic: true, pixelsPerPoint: pixelsPerPoint, limit: nil)
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            restoreDynamicResolution(for: window)
        }
        if let target = fixedResolution.target(agentReady: isDynamicResolutionSupported, current: vmDisplay.displaySize) {
            vmDisplay.requestResolution(CGRect(origin: .zero, size: target))
        }
    }

    static func requestedGuestSize(for contentSize: CGSize, pixelsPerPoint: CGFloat, current: CGSize) -> CGSize? {
        let target = CGSize(width: (contentSize.width * pixelsPerPoint).rounded(),
                            height: (contentSize.height * pixelsPerPoint).rounded())
        guard target.width > 0, target.height > 0, target != current else { return nil }
        return target
    }

    struct GuestResize: Equatable {
        let current: CGSize
        let target: CGSize
    }

    static func guestResize(for contentSize: CGSize, pixelsPerPoint: CGFloat, current: CGSize, fixed: Bool = false) -> GuestResize? {
        guard !fixed, let target = requestedGuestSize(for: contentSize, pixelsPerPoint: pixelsPerPoint, current: current) else { return nil }
        return GuestResize(current: current, target: target)
    }

    private func guestResize(for window: NSWindow) -> GuestResize? {
        guard isDisplaySizeDynamic, let vmDisplay = vmDisplay, !window.inLiveResize,
              isFullScreen == window.styleMask.contains(.fullScreen) else { return nil }
        let pixelsPerPoint = displayConfig!.isNativeResolution ? window.backingScaleFactor : 1
        return Self.guestResize(for: metalView.bounds.size, pixelsPerPoint: pixelsPerPoint, current: vmDisplay.displaySize,
                                fixed: usesFixedResolution)
    }

    private func updateGuestResolution(for window: NSWindow) {
        guard let request = guestResize(for: window), let vmDisplay = vmDisplay else { return }
        logger.debug("Requesting resolution: (\(request.target.width), \(request.target.height))")
        vmDisplay.requestResolution(CGRect(origin: .zero, size: request.target))
        // The SPICE agent may not be ready immediately after connecting. Retry only
        // once, and never override a mode selected in the guest in the meantime.
        guard isFullScreen else { return }
        let retry = DispatchWorkItem { [weak self, weak window, weak vmDisplay] in
            guard let self = self, let window = window, let vmDisplay = vmDisplay,
                  self.vmDisplay === vmDisplay, self.isFullScreen, self.guestResize(for: window) == request else { return }
            vmDisplay.requestResolution(CGRect(origin: .zero, size: request.target))
        }
        debounceResize = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + resizeDebounceSecs, execute: retry)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !self.isDisplaySizeDynamic else {
            return frameSize
        }
        let newSize = updateHostScaling(for: sender, frameSize: frameSize)
        if isFullScreen {
            return frameSize
        } else {
            return newSize
        }
    }
    
    func windowDidResize(_ notification: Notification) {
        if let window = window {
            scheduleDynamicResize(for: window)
        }
    }

    private func cancelPendingResize() {
        debounceResize?.cancel()
        debounceResize = nil
    }

    private func scheduleDynamicResize(for window: NSWindow) {
        guard isDisplaySizeDynamic else { return }
        cancelPendingResize()
        // A locked guest can ignore mode changes. Keep the current image fitted to
        // the user's window until SPICE reports an actual change in display size.
        _ = updateHostScaling(for: window, frameSize: window.frame.size)
        if window.inLiveResize || isFullScreen != window.styleMask.contains(.fullScreen) {
            return
        }
        // Accessibility and other programmatic changes may have no live resize end.
        debounceResize = DispatchWorkItem { [weak self, weak window] in
            guard let window = window, !window.inLiveResize else { return }
            self?._handleResizeEnd(for: window)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + resizeDebounceSecs, execute: debounceResize!)
    }
    
    func windowDidEndLiveResize(_ notification: Notification) {
        guard self.isDisplaySizeDynamic, let window = self.window else {
            return
        }
        _handleResizeEnd(for: window)
    }
    
    private func _handleResizeEnd(for window: NSWindow) {
        cancelPendingResize()
        if usesFixedResolution && !isFullScreen && !window.styleMask.contains(.fullScreen) {
            saveDynamicResolution()
        } else {
            updateGuestResolution(for: window)
        }
    }

    static func resolutionAfterFullScreenChange(_ saved: UTMRegistryEntry.Resolution?, isFullScreen: Bool,
                                                dynamic: Bool) -> UTMRegistryEntry.Resolution? {
        // Keep the user's latest choice if SPICE disconnects between entering and leaving full screen.
        guard dynamic || saved != nil else { return nil }
        var resolution = saved ?? UTMRegistryEntry.Resolution()
        resolution.isFullscreen = isFullScreen
        return resolution
    }

    private func finishFullScreenTransition(_ fullScreen: Bool) {
        isFullScreen = fullScreen
        guard displayConfig?.isDynamicResolution == true, let window = window else { return }
        let saved = vm.registryEntry.resolutionSettings[id]
        if let updated = Self.resolutionAfterFullScreenChange(saved, isFullScreen: fullScreen, dynamic: isDisplaySizeDynamic), updated != saved {
            vm.registryEntry.resolutionSettings[id] = updated
        }
        guard isDisplaySizeDynamic else { return }
        window.contentView?.layoutSubtreeIfNeeded()
        scheduleDynamicResize(for: window)
    }
    
    func windowDidEnterFullScreen(_ notification: Notification) {
        finishFullScreenTransition(true)
        if isFullScreenAutoCapture {
            captureMouse()
        }
    }
    
    func windowDidExitFullScreen(_ notification: Notification) {
        finishFullScreenTransition(false)
        if isFullScreenAutoCapture {
            releaseMouse()
        }
    }
    
    func windowDidBecomeMain(_ notification: Notification) {
        // Do not capture mouse if user did not clicked inside the metalView because the window will be draged if user hold the mouse button.
        guard let window = window,
              window.mouseLocationOutsideOfEventStream.y < metalView.frame.height,
              captureMouseToolbarButton.state == .off,
              isWindowFocusAutoCapture else {
            return
        }
        captureMouse()
    }
    
    func windowDidResignMain(_ notification: Notification) {
        releaseMouse()
    }
    
    override func windowDidBecomeKey(_ notification: Notification) {
        if isFullScreen && isFullScreenAutoCapture {
            captureMouse()
        }
        super.windowDidBecomeKey(notification)
    }
    
    override func windowDidResignKey(_ notification: Notification) {
        releaseMouse()
        super.windowDidResignKey(notification)
    }
}

// MARK: - Save and restore resolution
@MainActor extension VMDisplayQemuMetalWindowController {
    func saveDynamicResolution() {
        guard isDisplaySizeDynamic else {
            return
        }
        var resolution = UTMRegistryEntry.Resolution()
        resolution.isFullscreen = isFullScreen
        resolution.size = displaySize
        if usesFixedResolution, let window = window {
            let pixelsPerPoint = displayConfig!.isNativeResolution ? window.backingScaleFactor : 1
            resolution.size = Self.requestedGuestSize(for: metalView.bounds.size, pixelsPerPoint: pixelsPerPoint, current: .zero) ?? displaySize
        }
        vm.registryEntry.resolutionSettings[id] = resolution
    }

    enum ResolutionRestore: Equatable {
        case enterFullScreen
        case fitWindow
        case restoreWindow(CGSize)
        case useSavedSize(CGSize)
    }

    static func resolutionToRestore(_ saved: UTMRegistryEntry.Resolution?, isFullScreen: Bool, fixed: Bool = false) -> ResolutionRestore? {
        if isFullScreen {
            return .fitWindow
        }
        guard let saved = saved else { return fixed ? .fitWindow : nil }
        if saved.isFullscreen {
            return .enterFullScreen
        }
        guard saved.size != .zero else { return .fitWindow }
        return fixed ? .restoreWindow(saved.size) : .useSavedSize(saved.size)
    }

    func restoreDynamicResolution(for window: NSWindow) {
        guard isDisplaySizeDynamic, isFullScreen == window.styleMask.contains(.fullScreen) else { return }
        switch Self.resolutionToRestore(vm.registryEntry.resolutionSettings[id], isFullScreen: isFullScreen, fixed: usesFixedResolution) {
        case .enterFullScreen:
            window.toggleFullScreen(self)
        case .fitWindow:
            scheduleDynamicResize(for: window)
        case .restoreWindow(let size):
            // The saved dimensions describe the host window, never a guest mode request.
            updateHostFrame(forGuestResolution: size)
            window.contentView?.layoutSubtreeIfNeeded()
            scheduleDynamicResize(for: window)
        case .useSavedSize(let size):
            if let vmDisplay = vmDisplay, vmDisplay.displaySize != size {
                vmDisplay.requestResolution(CGRect(origin: .zero, size: size))
            }
        case nil:
            break
        }
    }
}

// MARK: - Input events
extension VMDisplayQemuMetalWindowController: VMMetalViewInputDelegate {
    var shouldUseCmdOptForCapture: Bool {
        isAlternativeCaptureKey || NSWorkspace.shared.isVoiceOverEnabled
    }

    func captureMouse() {
        guard NSApp.modalWindow == nil && window?.attachedSheet == nil else {
            return // don't capture if modal is shown
        }
        let action = { () -> Void in
            self.relativeMotion = RelativeMouseMotion()
            self.qemuVM.requestInputTablet(false)
            self.metalView?.captureMouse()
            
            self.captureMouseToolbarButton.state = .on
            
            let format = NSLocalizedString("Press %@ to release cursor", comment: "VMDisplayQemuMetalWindowController")
            let keys = NSLocalizedString(self.shouldUseCmdOptForCapture ? "⌘+⌥" : "⌃+⌥", comment: "VMDisplayQemuMetalWindowController")
            self.window?.subtitle = String.localizedStringWithFormat(format, keys)
            
            self.window?.makeFirstResponder(self.metalView)
            self.syncCapsLock()
        }
        if !isCursorCaptureAlertShown || (isFullScreen && !isFullscreenCursorCaptureAlertShown) {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("Captured mouse", comment: "VMDisplayQemuMetalWindowController")
            
            let format = NSLocalizedString("To release the mouse cursor, press %@ at the same time.", comment: "VMDisplayQemuMetalWindowController")
            let keys = NSLocalizedString(self.shouldUseCmdOptForCapture ? "⌘+⌥ (Cmd+Opt)" : "⌃+⌥ (Ctrl+Opt)", comment: "VMDisplayQemuMetalWindowController")
            alert.informativeText = String.localizedStringWithFormat(format, keys)
            
            alert.showsSuppressionButton = true
            alert.beginSheetModal(for: window!) { _ in
                if alert.suppressionButton?.state ?? .off == .on {
                    self.isCursorCaptureAlertShown = true
                    if self.isFullScreen {
                        self.isFullscreenCursorCaptureAlertShown = true
                    }
                }
                DispatchQueue.main.async(execute: action)
            }
        } else {
            action()
        }
    }
    
    func releaseMouse() {
        relativeMotion = RelativeMouseMotion()
        syncCapsLock()
        qemuVM.requestInputTablet(true)
        metalView?.releaseMouse()
        self.captureMouseToolbarButton.state = .off
        self.window?.subtitle = defaultSubtitle
    }
    
    static func guestPosition(for point: CGPoint, viewSize: CGSize, drawableSize: CGSize, displaySize: CGSize,
                              viewportScale: CGFloat, viewportOrigin: CGPoint) -> (point: CGPoint, cursorScale: CGFloat)? {
        guard viewSize.width > 0, viewSize.height > 0, drawableSize.width > 0, drawableSize.height > 0,
              displaySize.width > 0, displaySize.height > 0, viewportScale > 0 else {
            return nil
        }
        // Convert AppKit's bottom-left origin to the drawable's top-left origin.
        let x = point.x * drawableSize.width / viewSize.width
        let y = (viewSize.height - point.y) * drawableSize.height / viewSize.height
        // CocoaSpice centers the scaled display, then offsets it in drawable pixels.
        let left = (drawableSize.width - displaySize.width * viewportScale) / 2 + viewportOrigin.x
        let top = (drawableSize.height - displaySize.height * viewportScale) / 2 + viewportOrigin.y
        let guestX = (x - left) / viewportScale
        let guestY = (y - top) / viewportScale
        let position = CGPoint(x: min(max(guestX, 0), displaySize.width - 1),
                               y: min(max(guestY, 0), displaySize.height - 1))
        // In the black bars the guest pointer stays clamped to the edge.
        // A zero scale selects the software cursor there without discarding its shape.
        let inside = guestX >= 0 && guestX < displaySize.width && guestY >= 0 && guestY < displaySize.height
        return (position, inside ? viewportScale * viewSize.width / drawableSize.width : 0)
    }

    func mouseMove(absolutePoint: CGPoint, buttonMask: CSInputButton) {
        guard window != nil, let metalView = metalView, let renderer = renderer, let display = vmDisplay else { return }
        guard let vmInput = vmInput, !vmInput.serverModeCursor else {
            metalView.clearGuestCursor()
            logger.trace("requesting client mode cursor")
            qemuVM.requestInputTablet(true)
            return
        }
        guard let hit = Self.guestPosition(for: absolutePoint, viewSize: metalView.bounds.size,
                                           drawableSize: metalView.drawableSize, displaySize: display.displaySize,
                                           viewportScale: renderer.viewportScale, viewportOrigin: renderer.viewportOrigin) else {
            return
        }
        let point = hit.point
        logger.trace("move cursor: cocoa (\(absolutePoint.x), \(absolutePoint.y)), native (\(point.x), \(point.y))")
        vmInput.sendMousePosition(buttonMask, absolutePoint: point, forMonitorID: display.monitorID)
        let cursor: CSCursor? = display.cursor
        #if UTM_SPICE_HOST_CURSOR
        if displayConfig?.usesHostCursor == true {
            metalView.trackGuestCursor(cursor, scale: hit.cursorScale)
        }
        #endif
        cursor?.move(to: point)
    }
    
    struct RelativeMouseMotion {
        private var remainder: CGPoint = .zero

        /// SPICE accepts integer deltas. Carry the fraction in SPICE coordinates
        /// so slow movement survives without buffering events or scaling input.
        mutating func next(for point: CGPoint, buttonMask: CSInputButton) -> CGPoint? {
            let x = point.x + remainder.x
            let y = -point.y + remainder.y
            // Always break ties in the same direction so a half-unit remainder
            // cannot turn successive integer deltas into alternating 0 and 2.
            let delta = CGPoint(x: floor(x + 0.5), y: floor(y + 0.5))
            remainder = CGPoint(x: x - delta.x, y: y - delta.y)
            return delta == .zero && buttonMask.isEmpty ? nil : delta
        }
    }

    func mouseMove(relativePoint: CGPoint, buttonMask: CSInputButton) {
        guard let vmInput = vmInput, vmInput.serverModeCursor else {
            relativeMotion = RelativeMouseMotion()
            logger.trace("requesting server mode cursor")
            qemuVM.requestInputTablet(false)
            return
        }
        guard let translated = relativeMotion.next(for: relativePoint, buttonMask: buttonMask) else { return }
        vmInput.sendMouseMotion(buttonMask, relativePoint: translated, forMonitorID: vmDisplay?.monitorID ?? 0)
    }
    
    private func modifyMouseButton(_ button: CSInputButton) -> CSInputButton {
        let buttonMod: CSInputButton
        if button.contains(.left) && ctrlKeyDown && isCtrlRightClick {
            buttonMod = button.subtracting(.left).union(.right)
        } else {
            buttonMod = button
        }
        return buttonMod
    }
    
    func mouseDown(button: CSInputButton, mask: CSInputButton) {
        vmInput?.sendMouseButton(modifyMouseButton(button), mask: modifyMouseButton(mask), pressed: true)
    }
    
    func mouseUp(button: CSInputButton, mask: CSInputButton) {
        vmInput?.sendMouseButton(modifyMouseButton(button), mask: modifyMouseButton(mask), pressed: false)
    }
    
    func mouseScroll(dy: CGFloat, buttonMask: CSInputButton) {
        let scrollDy = isInvertScroll ? -dy : dy
        vmInput?.sendMouseScroll(.smooth, buttonMask: buttonMask, dy: scrollDy)
    }
    
    private func sendExtendedKey(_ button: CSInputKey, keyCode: Int) {
        if (keyCode & 0xFF00) == 0xE000 {
            vmInput?.send(button, code: Int32(0x100 | (keyCode & 0xFF)))
        } else if keyCode >= 0x100 {
            logger.warning("ignored invalid keycode \(keyCode)");
        } else {
            vmInput?.send(button, code: Int32(keyCode))
        }
    }
    
    func keyDown(scanCode: Int) {
        if (scanCode & 0xFF) == 0x1D { // Ctrl
            ctrlKeyDown = true
        }
        if !isCapsLockKey && (scanCode & 0xFF) == 0x3A { // Caps Lock
            return
        }
        sendExtendedKey(.press, keyCode: scanCode)
    }
    
    func keyUp(scanCode: Int) {
        if (scanCode & 0xFF) == 0x1D { // Ctrl
            ctrlKeyDown = false
        }
        if !isCapsLockKey && (scanCode & 0xFF) == 0x3A { // Caps Lock
            return
        }
        sendExtendedKey(.release, keyCode: scanCode)
    }
    
    private func handleCaptureKeys(for event: NSEvent) -> Bool {
        // if captured we route all keyevents to view
        if let metalView = metalView, metalView.isMouseCaptured {
            if event.type == .keyDown {
                metalView.keyDown(with: event)
            } else if event.type == .keyUp {
                metalView.keyUp(with: event)
            }
            return true
        }
        
        if event.modifierFlags.contains(.command) && event.type == .keyUp {
            // for some reason, macOS doesn't like to send Cmd+KeyUp
            metalView.keyUp(with: event)
            return false
        }
        if event.type == .keyDown && (event.keyCode == kVK_JIS_Eisu || event.keyCode == kVK_JIS_Kana) {
            // Eisu and Kana keydown events are swallowed and sent directly to IME
            metalView.keyDown(with: event)
            return true
        }
        return false
    }
    
    /// Syncs the host caps lock state with the guest
    /// - Parameter modifier: An NSEvent modifier, or nil to get the current system state
    func syncCapsLock(with modifier: NSEvent.ModifierFlags? = nil) {
        guard !isCapsLockKey else {
            // ignore sync if user disabled it
            return
        }
        guard let vmInput = vmInput else {
            return
        }
        let capsLock: Bool
        if let modifier = modifier {
            capsLock = modifier.contains(.capsLock)
        } else {
            let status = CGEventSource.flagsState(.hidSystemState)
            capsLock = status.contains(.maskAlphaShift)
        }
        var locks = vmInput.keyLock
        if capsLock {
            locks.update(with: .caps)
        } else {
            locks.subtract(.caps)
        }
        vmInput.keyLock = locks
    }
    
    /// Update virtual num lock status if we force num pad to on
    func didUseNumericPad() {
        guard isNumLockForced else {
            return // nothing to do
        }
        guard let vmInput = vmInput else {
            return
        }
        if !vmInput.keyLock.contains(.num) {
            vmInput.keyLock.insert(.num)
        }
    }
}

// MARK: - Keyboard shortcuts menu
extension VMDisplayQemuMetalWindowController {
    override func updateKeyboardShortcutMenu(_ menu: NSMenu) {
        let keyboardShortcuts = UTMKeyboardShortcuts.shared.loadKeyboardShortcuts()
        for (index, keyboardShortcut) in keyboardShortcuts.enumerated() {
            let item = NSMenuItem()
            item.title = keyboardShortcut.title
            item.target = self
            item.action = #selector(keyboardShortcutHandler)
            item.tag = index
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let item = NSMenuItem()
        item.title = NSLocalizedString("Edit…", comment: "VMDisplayQemuMetalWindowController")
        item.target = self
        item.action = #selector(keyboardShortcutEdit)
        menu.addItem(item)
    }
    
    @MainActor @objc private func keyboardShortcutHandler(sender: AnyObject) {
        let keyboardShortcuts = UTMKeyboardShortcuts.shared.loadKeyboardShortcuts()
        let item = sender as! NSMenuItem
        let index = item.tag
        guard index < keyboardShortcuts.count else {
            return
        }
        let keys = keyboardShortcuts[index]
        withErrorAlert {
            try await self.qemuVM.monitor?.sendKeys(keys)
        }
    }
    
    @MainActor @objc private func keyboardShortcutEdit(sender: AnyObject) {
        guard let window = window else {
            return
        }
        let content = NSHostingController(rootView: VMKeyboardShortcutsView {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
        }.padding())
        var fittingSize = content.view.fittingSize
        fittingSize.width = 400
        let sheetWindow = NSWindow(contentViewController: content)
        sheetWindow.setContentSize(fittingSize)
        window.beginSheet(sheetWindow)
    }
}
