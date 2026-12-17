import Foundation

// MARK: - Capabilities (phone → mac)

public enum CameraPosition: String, Codable, Sendable { case front, back, external }
public enum LensKind: String, Codable, Sendable { case ultraWide, wide, telephoto, trueDepth, dual, triple, other }

public struct CameraFormatInfo: Codable, Hashable, Sendable {
    /// Sensor-native (landscape) dimensions.
    public var width: Int
    public var height: Int
    public var maxFPS: Double
    public var hdr: Bool
    public init(width: Int, height: Int, maxFPS: Double, hdr: Bool) {
        self.width = width; self.height = height; self.maxFPS = maxFPS; self.hdr = hdr
    }
}

public struct CameraInfo: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var position: CameraPosition
    public var lens: LensKind
    public var formats: [CameraFormatInfo]
    public var minZoom: Double
    public var maxZoom: Double
    public var hasTorch: Bool
    public var manualFocus: Bool
    public var manualExposure: Bool
    public var minISO: Double
    public var maxISO: Double
    public var minShutter: Double
    public var maxShutter: Double
    public init(id: String, name: String, position: CameraPosition, lens: LensKind, formats: [CameraFormatInfo],
                minZoom: Double, maxZoom: Double, hasTorch: Bool, manualFocus: Bool, manualExposure: Bool,
                minISO: Double, maxISO: Double, minShutter: Double, maxShutter: Double) {
        self.id = id; self.name = name; self.position = position; self.lens = lens; self.formats = formats
        self.minZoom = minZoom; self.maxZoom = maxZoom; self.hasTorch = hasTorch; self.manualFocus = manualFocus
        self.manualExposure = manualExposure; self.minISO = minISO; self.maxISO = maxISO
        self.minShutter = minShutter; self.maxShutter = maxShutter
    }

    /// Highest frame rate available at a given capture height (1080 / 2160).
    public func maxFPS(atHeight h: Int) -> Double {
        formats.filter { min($0.width, $0.height) == h }.map(\.maxFPS).max() ?? 0
    }
}

public struct Hello: Codable, Equatable, Sendable {
    public var protocolVersion: Int
    public var deviceName: String
    public var model: String
    public var systemVersion: String
    public var cameras: [CameraInfo]
    public init(protocolVersion: Int = Wire.protocolVersion, deviceName: String, model: String, systemVersion: String, cameras: [CameraInfo]) {
        self.protocolVersion = protocolVersion; self.deviceName = deviceName; self.model = model
        self.systemVersion = systemVersion; self.cameras = cameras
    }
}

// MARK: - Stream configuration (mac → phone)

public enum Stabilization: String, Codable, CaseIterable, Sendable { case off, standard, cinematic, auto }

public struct StreamConfig: Codable, Hashable, Sendable {
    public var cameraID: String?
    /// Sensor mode short side: 1080 or 2160.
    public var captureHeight: Int
    public var fps: Int
    public var canvas: Canvas
    public var codec: VideoCodecName
    public var bitrateKbps: Int
    public var stabilization: Stabilization
    public var hdr: Bool
    public var phoneAudio: Bool
    public var localBackup: Bool
    /// How the phone is held. nil (older Macs) = use `canvas.rotation` as-is.
    public var mount: Mount?

    public init(cameraID: String? = nil, captureHeight: Int = 1080, fps: Int = 30, canvas: Canvas = .portrait1080,
                codec: VideoCodecName = .hevc, bitrateKbps: Int = 20_000, stabilization: Stabilization = .standard,
                hdr: Bool = false, phoneAudio: Bool = false, localBackup: Bool = false, mount: Mount? = .auto) {
        self.cameraID = cameraID; self.captureHeight = captureHeight; self.fps = fps; self.canvas = canvas
        self.codec = codec; self.bitrateKbps = bitrateKbps; self.stabilization = stabilization; self.hdr = hdr
        self.phoneAudio = phoneAudio; self.localBackup = localBackup; self.mount = mount
    }
}

public enum VideoCodecName: String, Codable, CaseIterable, Sendable {
    case h264, hevc
    public var wire: VideoCodec { self == .h264 ? .h264 : .hevc }
}

// MARK: - Camera controls (mac → phone)

public struct FocusControl: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case continuous, locked, auto }
    public var mode: Mode
    /// 0…1 lens position, for `.locked`.
    public var lensPosition: Double?
    /// Normalized point of interest (0…1 in the *portrait output* frame).
    public var pointX: Double?
    public var pointY: Double?
    public init(mode: Mode, lensPosition: Double? = nil, pointX: Double? = nil, pointY: Double? = nil) {
        self.mode = mode; self.lensPosition = lensPosition; self.pointX = pointX; self.pointY = pointY
    }
}

public struct ExposureControl: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case continuous, locked, custom }
    public var mode: Mode
    public var iso: Double?
    /// Seconds.
    public var shutter: Double?
    public init(mode: Mode, iso: Double? = nil, shutter: Double? = nil) { self.mode = mode; self.iso = iso; self.shutter = shutter }
}

public struct WhiteBalanceControl: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case continuous, locked }
    public var mode: Mode
    /// Kelvin; when set with `.locked`, applied via temperature/tint conversion.
    public var temperature: Double?
    public var tint: Double?
    public init(mode: Mode, temperature: Double? = nil, tint: Double? = nil) { self.mode = mode; self.temperature = temperature; self.tint = tint }
}

public struct CameraControl: Codable, Equatable, Sendable {
    public var zoom: Double?
    public var focus: FocusControl?
    public var exposure: ExposureControl?
    public var exposureBias: Double?
    public var whiteBalance: WhiteBalanceControl?
    /// 0 = off, (0, 1] = torch level.
    public var torch: Double?
    /// 0 = off, (0, 1] = subtle face-only skin smoothing strength (applied on the phone before encoding).
    public var skinSmoothing: Double?
    public init(zoom: Double? = nil, focus: FocusControl? = nil, exposure: ExposureControl? = nil, exposureBias: Double? = nil,
                whiteBalance: WhiteBalanceControl? = nil, torch: Double? = nil, skinSmoothing: Double? = nil) {
        self.zoom = zoom; self.focus = focus; self.exposure = exposure; self.exposureBias = exposureBias
        self.whiteBalance = whiteBalance; self.torch = torch; self.skinSmoothing = skinSmoothing
    }
}

// MARK: - Status (phone → mac)

public enum ThermalLevel: String, Codable, Sendable { case nominal, fair, serious, critical }

public struct PhoneStatus: Codable, Equatable, Sendable {
    public var battery: Double
    public var charging: Bool
    public var thermal: ThermalLevel
    public var fps: Double
    public var bitrateKbps: Int
    public var width: Int
    public var height: Int
    public var cameraID: String?
    public var backupRecording: Bool
    /// Live camera values so the Mac UI can mirror auto modes.
    public var iso: Double?
    public var shutter: Double?
    public var lensPosition: Double?
    public var temperature: Double?
    public var zoom: Double?
    /// Rotation the camera is actually using (0/90/180/270), so the Mac knows how the phone is held.
    public var rotation: Int?
    /// The phone's own orientation right now (horizon-level angle), even while a take holds the old one.
    public var deviceRotation: Int?
    public init(battery: Double, charging: Bool, thermal: ThermalLevel, fps: Double, bitrateKbps: Int, width: Int, height: Int,
                cameraID: String?, backupRecording: Bool, iso: Double? = nil, shutter: Double? = nil, lensPosition: Double? = nil,
                temperature: Double? = nil, zoom: Double? = nil, rotation: Int? = nil, deviceRotation: Int? = nil) {
        self.battery = battery; self.charging = charging; self.thermal = thermal; self.fps = fps; self.bitrateKbps = bitrateKbps
        self.width = width; self.height = height; self.cameraID = cameraID; self.backupRecording = backupRecording
        self.iso = iso; self.shutter = shutter; self.lensPosition = lensPosition; self.temperature = temperature; self.zoom = zoom
        self.rotation = rotation; self.deviceRotation = deviceRotation
    }
}

public struct RemoteError: Codable, Equatable, Sendable {
    public var code: String
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

// MARK: - Envelope

public enum ControlMessage: Equatable, Sendable {
    case hello(Hello)
    case config(StreamConfig)
    case control(CameraControl)
    case requestKeyframe
    case status(PhoneStatus)
    case error(RemoteError)
    case backup(start: Bool)
    /// Teleprompter script/position (Mac → iPhone).
    case prompter(PrompterState)
    /// Teleprompter control from the phone (iPhone → Mac).
    case prompterCommand(PrompterCommand)
    /// A script written or edited on the phone (iPhone → Mac); replaces the Mac's script.
    case prompterText(String)
    /// Move the script to a position 0…1 (iPhone → Mac), e.g. after dragging the text.
    case prompterSeek(Double)
    /// Mac → iPhone, sent only over a USB link (the cable is already trusted): the Wi-Fi pairing key,
    /// so Wi-Fi works afterwards without scanning a QR code.
    case pairOverUSB(PairingRecord)
    /// Mac → iPhone: a take started/stopped. While recording the phone keeps its orientation (an auto-rotate mid-take
    /// would change the frame size) and shows a REC badge.
    case recording(Bool)
    /// A message type this build does not know; ignored by receivers.
    case unknown(String)
}

extension ControlMessage: Codable {
    private enum Key: String, CodingKey { case type, hello, config, control, status, error, start, prompter, command, text, pairing, position, active }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "hello": self = .hello(try c.decode(Hello.self, forKey: .hello))
        case "config": self = .config(try c.decode(StreamConfig.self, forKey: .config))
        case "control": self = .control(try c.decode(CameraControl.self, forKey: .control))
        case "requestKeyframe": self = .requestKeyframe
        case "status": self = .status(try c.decode(PhoneStatus.self, forKey: .status))
        case "error": self = .error(try c.decode(RemoteError.self, forKey: .error))
        case "backup": self = .backup(start: try c.decode(Bool.self, forKey: .start))
        case "prompter": self = .prompter(try c.decode(PrompterState.self, forKey: .prompter))
        case "recording": self = .recording(try c.decode(Bool.self, forKey: .active))
        case "pairOverUSB": self = .pairOverUSB(try c.decode(PairingRecord.self, forKey: .pairing))
        case "prompterSeek": self = .prompterSeek(try c.decode(Double.self, forKey: .position))
        case "prompterText": self = .prompterText(try c.decode(String.self, forKey: .text))
        case "prompterCommand":
            // An unknown command from a newer build is ignored rather than failing the whole message.
            if let cmd = try? c.decode(PrompterCommand.self, forKey: .command) { self = .prompterCommand(cmd) } else { self = .unknown(type) }
        default: self = .unknown(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .hello(let h): try c.encode("hello", forKey: .type); try c.encode(h, forKey: .hello)
        case .config(let s): try c.encode("config", forKey: .type); try c.encode(s, forKey: .config)
        case .control(let k): try c.encode("control", forKey: .type); try c.encode(k, forKey: .control)
        case .requestKeyframe: try c.encode("requestKeyframe", forKey: .type)
        case .status(let s): try c.encode("status", forKey: .type); try c.encode(s, forKey: .status)
        case .error(let e): try c.encode("error", forKey: .type); try c.encode(e, forKey: .error)
        case .backup(let start): try c.encode("backup", forKey: .type); try c.encode(start, forKey: .start)
        case .prompter(let p): try c.encode("prompter", forKey: .type); try c.encode(p, forKey: .prompter)
        case .pairOverUSB(let r): try c.encode("pairOverUSB", forKey: .type); try c.encode(r, forKey: .pairing)
        case .recording(let on): try c.encode("recording", forKey: .type); try c.encode(on, forKey: .active)
        case .prompterSeek(let p): try c.encode("prompterSeek", forKey: .type); try c.encode(p, forKey: .position)
        case .prompterText(let t): try c.encode("prompterText", forKey: .type); try c.encode(t, forKey: .text)
        case .prompterCommand(let cmd): try c.encode("prompterCommand", forKey: .type); try c.encode(cmd, forKey: .command)
        case .unknown(let t): try c.encode(t, forKey: .type)
        }
    }
}
