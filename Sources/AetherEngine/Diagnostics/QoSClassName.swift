import Darwin

/// Canonical name for a QoS class, reported by self-retuning producers (AE#286, AE#519).
enum QoSClass {
    static func name(_ c: qos_class_t) -> String {
        switch c {
        case QOS_CLASS_USER_INTERACTIVE: return "userInteractive"
        case QOS_CLASS_USER_INITIATED: return "userInitiated"
        case QOS_CLASS_DEFAULT: return "default"
        case QOS_CLASS_UTILITY: return "utility"
        case QOS_CLASS_BACKGROUND: return "background"
        default: return "unspecified"
        }
    }
}
