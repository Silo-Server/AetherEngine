import CoreGraphics
import CoreText
import Foundation
import MediaAccessibility
import os

/// User's system caption style (Settings > Accessibility > Subtitles & Captioning) for software rendering.
public struct SubtitleCaptionStyle: Sendable, Equatable {
    public enum EdgeStyle: Sendable, Equatable { case none, raised, depressed, uniform, dropShadow }
    public enum Precedence: Sendable, Equatable { case overridesCue, yieldsToCue }

    public struct Choice<Value: Sendable & Equatable>: Sendable, Equatable {
        public var value: Value
        public var precedence: Precedence
        public init(_ value: Value, precedence: Precedence = .overridesCue) { self.value = value; self.precedence = precedence }
        public func resolved(cue: Value?) -> Value { precedence == .overridesCue ? value : (cue ?? value) }
    }

    public var fontName: Choice<String>?
    public var sizeScale: Double
    public var textColor: Choice<SubtitleColor>?
    public var textOpacity: Choice<Double>?
    public var backgroundColor: Choice<SubtitleColor>?
    public var backgroundOpacity: Choice<Double>?
    public var windowColor: Choice<SubtitleColor>?
    public var windowOpacity: Choice<Double>?
    public var edgeStyle: Choice<EdgeStyle>?

    public init(fontName: Choice<String>? = nil, sizeScale: Double = 1, textColor: Choice<SubtitleColor>? = nil,
                textOpacity: Choice<Double>? = nil, backgroundColor: Choice<SubtitleColor>? = nil,
                backgroundOpacity: Choice<Double>? = nil, windowColor: Choice<SubtitleColor>? = nil,
                windowOpacity: Choice<Double>? = nil, edgeStyle: Choice<EdgeStyle>? = nil) {
        self.fontName = fontName; self.sizeScale = sizeScale; self.textColor = textColor; self.textOpacity = textOpacity
        self.backgroundColor = backgroundColor; self.backgroundOpacity = backgroundOpacity
        self.windowColor = windowColor; self.windowOpacity = windowOpacity; self.edgeStyle = edgeStyle
    }

    public static let standard = SubtitleCaptionStyle()
    static let defaultBackgroundOpacity = 0.6

    func resolvedTextColor(cueColor: SubtitleColor?) -> CGColor {
        Self.cgColor(textColor?.resolved(cue: cueColor) ?? cueColor ?? SubtitleColor(r: 255, g: 255, b: 255), opacity: textOpacity?.value ?? 1)
    }
    func resolvedFontName(cueFont: String?) -> String? { fontName?.resolved(cue: cueFont) ?? cueFont }
    var resolvedBackground: CGColor? {
        let opacity = backgroundOpacity?.value ?? Self.defaultBackgroundOpacity
        return opacity > 0 ? Self.cgColor(backgroundColor?.value ?? SubtitleColor(r: 0, g: 0, b: 0), opacity: opacity) : nil
    }
    var resolvedWindow: CGColor? {
        guard let opacity = windowOpacity?.value, opacity > 0 else { return nil }
        return Self.cgColor(windowColor?.value ?? SubtitleColor(r: 0, g: 0, b: 0), opacity: opacity)
    }
    private static func cgColor(_ c: SubtitleColor, opacity: Double) -> CGColor {
        CGColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: CGFloat(min(max(opacity, 0), 1)))
    }

    struct SystemValues: Equatable {
        struct Reading<Value: Equatable>: Equatable {
            var user: Value, factory: Value, useValue: Bool
            init(user: Value, factory: Value, useValue: Bool = false) { self.user = user; self.factory = factory; self.useValue = useValue }
        }
        var fontName: Reading<String?>, sizeScale: Reading<Double>, textColor: Reading<SubtitleColor>, textOpacity: Reading<Double>
        var backgroundColor: Reading<SubtitleColor>, backgroundOpacity: Reading<Double>
        var windowColor: Reading<SubtitleColor>, windowOpacity: Reading<Double>, edgeStyle: Reading<EdgeStyle?>
    }

    init(_ system: SystemValues) {
        func chosen<V>(_ r: SystemValues.Reading<V>) -> Choice<V>? {
            r.user == r.factory ? nil : Choice(r.user, precedence: r.useValue ? .overridesCue : .yieldsToCue)
        }
        func chosenOpt<V>(_ r: SystemValues.Reading<V?>) -> Choice<V>? {
            guard let v = r.user, r.user != r.factory else { return nil }
            return Choice(v, precedence: r.useValue ? .overridesCue : .yieldsToCue)
        }
        let sz = system.sizeScale
        self.init(fontName: chosenOpt(system.fontName), sizeScale: sz.user.isFinite && sz.user > 0 && sz.user != sz.factory ? sz.user : 1,
                  textColor: chosen(system.textColor), textOpacity: chosen(system.textOpacity),
                  backgroundColor: chosen(system.backgroundColor), backgroundOpacity: chosen(system.backgroundOpacity),
                  windowColor: chosen(system.windowColor), windowOpacity: chosen(system.windowOpacity),
                  edgeStyle: chosenOpt(system.edgeStyle))
    }

    nonisolated static func edgeStyle(forSystem raw: Int) -> EdgeStyle? {
        switch MACaptionAppearanceTextEdgeStyle(rawValue: raw) {
        case .none?: return EdgeStyle.none; case .raised?: return .raised; case .depressed?: return .depressed
        case .uniform?: return .uniform; case .dropShadow?: return .dropShadow; default: return nil
        }
    }

    public static func current() -> SubtitleCaptionStyle { SubtitleCaptionStyle(systemValues()) }

    private static func systemValues() -> SystemValues {
        typealias Domain = MACaptionAppearanceDomain
        func color(_ read: (Domain, UnsafeMutablePointer<MACaptionAppearanceBehavior>?) -> Unmanaged<CGColor>) -> SystemValues.Reading<SubtitleColor> {
            var b = MACaptionAppearanceBehavior.useContentIfAvailable
            return .init(user: subtitleColor(read(.user, &b).takeRetainedValue()),
                         factory: subtitleColor(read(.default, nil).takeRetainedValue()), useValue: b == .useValue)
        }
        func opacity(_ read: (Domain, UnsafeMutablePointer<MACaptionAppearanceBehavior>?) -> CGFloat) -> SystemValues.Reading<Double> {
            var b = MACaptionAppearanceBehavior.useContentIfAvailable
            return .init(user: Double(read(.user, &b)), factory: Double(read(.default, nil)), useValue: b == .useValue)
        }
        func font(_ domain: Domain, _ b: UnsafeMutablePointer<MACaptionAppearanceBehavior>?) -> String? {
            let desc = MACaptionAppearanceCopyFontDescriptorForStyle(domain, b, .default).takeRetainedValue()
            return CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute) as? String
        }
        var fb = MACaptionAppearanceBehavior.useContentIfAvailable, eb = MACaptionAppearanceBehavior.useContentIfAvailable
        return SystemValues(
            fontName: .init(user: font(.user, &fb), factory: font(.default, nil), useValue: fb == .useValue),
            sizeScale: .init(user: Double(MACaptionAppearanceGetRelativeCharacterSize(.user, nil)),
                             factory: Double(MACaptionAppearanceGetRelativeCharacterSize(.default, nil))),
            textColor: color(MACaptionAppearanceCopyForegroundColor), textOpacity: opacity(MACaptionAppearanceGetForegroundOpacity),
            backgroundColor: color(MACaptionAppearanceCopyBackgroundColor), backgroundOpacity: opacity(MACaptionAppearanceGetBackgroundOpacity),
            windowColor: color(MACaptionAppearanceCopyWindowColor), windowOpacity: opacity(MACaptionAppearanceGetWindowOpacity),
            edgeStyle: .init(user: edgeStyle(forSystem: MACaptionAppearanceGetTextEdgeStyle(.user, &eb).rawValue),
                             factory: edgeStyle(forSystem: MACaptionAppearanceGetTextEdgeStyle(.default, nil).rawValue), useValue: eb == .useValue))
    }

    private static func subtitleColor(_ color: CGColor) -> SubtitleColor {
        let rgb = CGColorSpace(name: CGColorSpace.sRGB).flatMap { color.converted(to: $0, intent: .defaultIntent, options: nil) } ?? color
        let c = rgb.components ?? []
        func byte(_ i: Int) -> UInt8 { i < c.count ? UInt8((min(max(c[i], 0), 1) * 255).rounded()) : 255 }
        return c.count >= 3 ? SubtitleColor(r: byte(0), g: byte(1), b: byte(2)) : SubtitleColor(r: byte(0), g: byte(0), b: byte(0))
    }

    fileprivate struct ObserveState: Sendable { var open = true, last: SubtitleCaptionStyle }

    public final class Observation: @unchecked Sendable {
        private let tokens: [NSObjectProtocol]
        private let state: OSAllocatedUnfairLock<ObserveState>
        fileprivate init(tokens: [NSObjectProtocol], state: OSAllocatedUnfairLock<ObserveState>) { self.tokens = tokens; self.state = state }
        deinit {
            state.withLock { $0.open = false }
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
                #if os(macOS)
                DistributedNotificationCenter.default().removeObserver(token)
                #endif
            }
        }
    }

    public static func observeChanges(_ handler: @escaping @Sendable (SubtitleCaptionStyle) -> Void) -> Observation {
        observeChanges(startingFrom: current(), handler)
    }

    static func observeChanges(startingFrom initial: SubtitleCaptionStyle,
                               fireSink: (@Sendable (@escaping @Sendable (Notification) -> Void) -> Void)? = nil,
                               _ handler: @escaping @Sendable (SubtitleCaptionStyle) -> Void) -> Observation {
        let state = OSAllocatedUnfairLock(initialState: ObserveState(last: initial))
        let name = Notification.Name(kMACaptionAppearanceSettingsChangedNotification as String)
        let fire: @Sendable (Notification) -> Void = { _ in
            guard state.withLock({ $0.open }) else { return }
            let style = current()
            if state.withLock({ s -> Bool in guard s.open, style != s.last else { return false }; s.last = style; return true }) {
                handler(style)
            }
        }
        fireSink?(fire)
        var tokens = [NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil, using: fire)]
        #if os(macOS)
        tokens.append(DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: nil, using: fire))
        #endif
        return Observation(tokens: tokens, state: state)
    }
}
