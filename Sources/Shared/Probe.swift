import CoreGraphics

/// Geometry of the click-to-pixel latency probe, in points from the remote display's top-left corner.
/// The host test window draws a patch there; the client clicks its centre and samples a pixel near its
/// top-left corner (away from the cursor arrow, which hangs down-right of the click point).
public enum ProbeGeometry {
    public static let patch = CGRect(x: 40, y: 200, width: 300, height: 300)
    public static var click: CGPoint { CGPoint(x: patch.midX, y: patch.midY) }
    public static var sample: CGPoint { CGPoint(x: patch.minX + 30, y: patch.minY + 30) }
    /// Editable text field in the test window: hovering it should switch the cursor to an I-beam.
    public static let textField = CGRect(x: 40, y: 600, width: 600, height: 60)
    /// Where `rhost --test-textedit` places a TextEdit window (a real, activatable app).
    public static let textEdit = CGRect(x: 700, y: 120, width: 1000, height: 700)
}
