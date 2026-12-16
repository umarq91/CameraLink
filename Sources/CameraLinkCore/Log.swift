import os

/// Structured logging (view with Console.app or `log stream --predicate 'subsystem == "app.camlink"'`).
public enum Log {
    public static let media = Logger(subsystem: "app.camlink", category: "media")
    public static let transport = Logger(subsystem: "app.camlink", category: "transport")
    public static let recorder = Logger(subsystem: "app.camlink", category: "recorder")
    public static let capture = Logger(subsystem: "app.camlink", category: "capture")
    public static let app = Logger(subsystem: "app.camlink", category: "app")
    public static let obs = Logger(subsystem: "app.camlink", category: "obs")
}
