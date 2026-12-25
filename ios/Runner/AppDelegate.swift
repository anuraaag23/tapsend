import Flutter
import UIKit
import AVFoundation
import AudioToolbox
import CoreGraphics
import CoreImage

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var audioChannel: FlutterMethodChannel?
  private var isStreamingAudio = false
  private var isMuted = false
  private var udpSocket: Int32 = -1
  private var receiveThread: Thread?
  private var sendThread: Thread?
  private var audioEngine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var ringtoneTimer: Timer?
  private var ringtonePlayer: AVAudioPlayer?
  private var bleMeshManager: BleMeshManager?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    setupAudioChannel(binaryMessenger: engineBridge.applicationRegistrar.messenger())
  }

  private func setupAudioChannel(binaryMessenger: FlutterBinaryMessenger) {
    if audioChannel != nil { return }
    let channel = FlutterMethodChannel(name: "com.tapsend.app/audio", binaryMessenger: binaryMessenger)
    self.audioChannel = channel
    if bleMeshManager == nil {
      bleMeshManager = BleMeshManager(messenger: binaryMessenger)
    }

    channel.setMethodCallHandler { [weak self] (call, result) in
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate released", details: nil))
        return
      }

      switch call.method {
      case "getDeviceName":
        result(UIDevice.current.name)

      case "enableMaxRefreshRate":
        result(120.0)

      case "getAudioOutputs":
        var outputs: [[String: Any]] = [
          ["id": "speaker", "name": "Speaker", "type": "speaker", "isActive": true],
          ["id": "earpiece", "name": "iPhone Earpiece", "type": "earpiece", "isActive": false]
        ]
        let currentRoute = AVAudioSession.sharedInstance().currentRoute
        for port in currentRoute.outputs {
          if port.portType == .bluetoothA2DP || port.portType == .bluetoothHFP || port.portType == .bluetoothLE {
            outputs.append(["id": "bluetooth", "name": port.portName, "type": "bluetooth", "isActive": true])
          } else if port.portType == .headphones || port.portType == .headsetMic {
            outputs.append(["id": "wired", "name": port.portName, "type": "wired", "isActive": true])
          }
        }
        result(outputs)

      case "setAudioOutput":
        let args = call.arguments as? [String: Any]
        let type = args?["type"] as? String ?? "speaker"
        let session = AVAudioSession.sharedInstance()
        do {
          if type == "speaker" {
            try session.overrideOutputAudioPort(.speaker)
          } else {
            try session.overrideOutputAudioPort(.none)
          }
          result(true)
        } catch {
          result(false)
        }

      case "setSpeakerphoneOn":
        let args = call.arguments as? [String: Any]
        let on = args?["on"] as? Bool ?? true
        let session = AVAudioSession.sharedInstance()
        do {
          try session.overrideOutputAudioPort(on ? .speaker : .none)
          result(true)
        } catch {
          result(false)
        }

      case "setProximityScreenOff":
        let args = call.arguments as? [String: Any]
        let enabled = args?["enabled"] as? Bool ?? false
        DispatchQueue.main.async {
          UIDevice.current.isProximityMonitoringEnabled = enabled
        }
        result(true)

      case "playRingtone":
        self.startRingtone()
        result(true)

      case "stopRingtone":
        self.stopRingtone()
        result(true)

      case "setCallActiveState":
        let args = call.arguments as? [String: Any]
        let isActive = args?["isActive"] as? Bool ?? false
        let session = AVAudioSession.sharedInstance()
        do {
          if isActive {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true)
          } else {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
          }
          result(true)
        } catch {
          result(false)
        }

      case "startVoiceStream":
        let args = call.arguments as? [String: Any]
        let targetIp = args?["targetIp"] as? String ?? ""
        let port = args?["port"] as? Int ?? 45457
        guard (0...65535).contains(port), !targetIp.isEmpty else {
          result(false)
          return
        }
        self.startAudioStreaming(targetIp: targetIp, port: UInt16(port))
        result(true)

      case "stopVoiceStream":
        self.stopAudioStreaming()
        result(true)

      case "setVoiceMute":
        let args = call.arguments as? [String: Any]
        self.isMuted = args?["muted"] as? Bool ?? false
        result(true)

      case "compressBgraToJpeg":
        guard let args = call.arguments as? [String: Any],
              let bgraData = args["bgra"] as? FlutterStandardTypedData,
              let width = args["width"] as? Int,
              let height = args["height"] as? Int,
              let bytesPerRow = args["bytesPerRow"] as? Int else {
          result(nil)
          return
        }
        let quality = args["quality"] as? Int ?? 75
        let isFront = args["isFront"] as? Bool ?? false
        DispatchQueue.global(qos: .userInteractive).async {
          let jpegBytes = self.encodeBgraToJpeg(
            data: bgraData.data,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            quality: CGFloat(quality) / 100.0,
            isFront: isFront
          )
          DispatchQueue.main.async {
            result(jpegBytes != nil ? FlutterStandardTypedData(bytes: jpegBytes!) : nil)
          }
        }

      case "compressYuvToJpeg":
        // Fallback for YUV frames on iOS
        result(nil)

      case "startBackgroundService", "stopBackgroundService", "requestIgnoreBatteryOptimizations":
        result(true)

      case "isBatteryOptimizationIgnored":
        result(true)

      case "moveTaskToBack":
        result(true)

      case "enterPipMode":
        result(false)

      case "startBluetoothDiscovery":
        result(false)

      case "getBondedDevices":
        result([])

      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  // MARK: - Ringtone Handling
  private func startRingtone() {
    DispatchQueue.main.async {
      self.ringtoneTimer?.invalidate()
      self.ringtoneTimer = nil
      AudioServicesPlaySystemSound(1005)
      self.ringtoneTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { _ in
        AudioServicesPlaySystemSound(1005)
      }
    }
  }

  private func stopRingtone() {
    DispatchQueue.main.async {
      self.ringtoneTimer?.invalidate()
      self.ringtoneTimer = nil
    }
  }

  // MARK: - P2P Voice Streaming (16kHz 16-bit Mono PCM over UDP port 45457)
  private func startAudioStreaming(targetIp: String, port: UInt16) {
    stopAudioStreaming()
    isStreamingAudio = true
    isMuted = false

    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .defaultToSpeaker])
      try session.setPreferredSampleRate(16000.0)
      try session.setPreferredIOBufferDuration(0.02) // 20ms buffer
      try session.setActive(true)
    } catch {
      print("[TapSend iOS] Failed to configure AVAudioSession: \(error)")
    }

    // Create UDP Socket for local P2P audio
    let sock = socket(AF_INET, SOCK_DGRAM, 0)
    if sock < 0 {
      print("[TapSend iOS] Failed to create UDP socket")
      return
    }
    self.udpSocket = sock

    // Allow broadcast and address reuse
    var opt: Int32 = 1
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &opt, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &opt, socklen_t(MemoryLayout<Int32>.size))

    // Bind to 0.0.0.0:port
    var bindAddr = sockaddr_in()
    bindAddr.sin_family = sa_family_t(AF_INET)
    bindAddr.sin_port = port.bigEndian
    bindAddr.sin_addr.s_addr = INADDR_ANY.bigEndian

    let bindRes = withUnsafePointer(to: &bindAddr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if bindRes < 0 {
      print("[TapSend iOS] Bind failed on port \(port)")
    }

    // Start Audio Engine for low-latency mic capture and speaker playback
    let engine = AVAudioEngine()
    self.audioEngine = engine

    let inputNode = engine.inputNode
    let bus = 0
    let inputFormat = inputNode.inputFormat(forBus: bus)

    // 16kHz 16-bit mono format
    guard let desiredFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true) else {
      print("[TapSend iOS] Failed to create 16kHz PCM format")
      return
    }

    let converter = AVAudioConverter(from: inputFormat, to: desiredFormat)
    let player = AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: desiredFormat)
    self.playerNode = player

    var destAddr = sockaddr_in()
    destAddr.sin_family = sa_family_t(AF_INET)
    destAddr.sin_port = port.bigEndian
    inet_pton(AF_INET, targetIp, &destAddr.sin_addr)

    // Microphone capture tap
    inputNode.installTap(onBus: bus, bufferSize: 320, format: inputFormat) { [weak self] (buffer, when) in
      guard let self = self, self.isStreamingAudio, !self.isMuted, self.udpSocket >= 0 else { return }
      guard let conv = converter, inputFormat.sampleRate > 0 else { return }
      let targetFrameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * (16000.0 / inputFormat.sampleRate))
      guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: desiredFormat, frameCapacity: max(targetFrameCapacity, 320)) else { return }

      var didSupply = false
      var error: NSError?
      conv.convert(to: convertedBuffer, error: &error) { inNumPackets, outStatus in
        if didSupply {
          outStatus.pointee = .noDataNow
          return nil
        }
        didSupply = true
        outStatus.pointee = .haveData
        return buffer
      }

      if let channelData = convertedBuffer.int16ChannelData {
        let byteCount = Int(convertedBuffer.frameLength) * MemoryLayout<Int16>.size
        if byteCount <= 0 { return }
        let rawPointer = UnsafeRawPointer(channelData.pointee)

        withUnsafePointer(to: &destAddr) {
          $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
            sendto(self.udpSocket, rawPointer, byteCount, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }

    do {
      try engine.start()
      player.play()
    } catch {
      print("[TapSend iOS] Failed to start AVAudioEngine: \(error)")
    }

    // Playback loop on background thread
    let recvThread = Thread { [weak self] in
      guard let self = self else { return }
      var buffer = [UInt8](repeating: 0, count: 2048)

      while self.isStreamingAudio {
        let sock = self.udpSocket
        if sock < 0 { break }
        let bytesRead = recv(sock, &buffer, buffer.count, 0)
        if bytesRead <= 0 {
          if !self.isStreamingAudio { break }
          continue
        }
        var offset = 0
        var length = bytesRead
        // Strip optional 4-byte 'T','A' header emitted by Android/cross-platform senders
        if length >= 4 && buffer[0] == 0x54 && buffer[1] == 0x41 {
          offset = 4
          length -= 4
        }
        let sampleCount = length / MemoryLayout<Int16>.size
        if sampleCount <= 0 { continue }
        guard let pcm = AVAudioPCMBuffer(pcmFormat: desiredFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = pcm.int16ChannelData?.pointee else { continue }
        pcm.frameLength = AVAudioFrameCount(sampleCount)
        buffer.withUnsafeBytes { raw in
          if let base = raw.baseAddress {
            memcpy(dst, base.advanced(by: offset), sampleCount * MemoryLayout<Int16>.size)
          }
        }
        if self.isStreamingAudio {
          player.scheduleBuffer(pcm, completionHandler: nil)
        }
      }
    }
    self.receiveThread = recvThread
    recvThread.name = "TapSendAudioReceiver"
    recvThread.start()
  }

  private func stopAudioStreaming() {
    isStreamingAudio = false
    isMuted = false

    if let player = playerNode {
      player.stop()
      playerNode = nil
    }
    if let engine = audioEngine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      audioEngine = nil
    }

    if udpSocket >= 0 {
      let sock = udpSocket
      udpSocket = -1
      shutdown(sock, SHUT_RDWR)
      close(sock)
    }

    receiveThread?.cancel()
    receiveThread = nil

    let session = AVAudioSession.sharedInstance()
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
  }

  // MARK: - Hardware Image Compression (BGRA to Upright JPEG)
  private static let sharedCiContext = CIContext(options: [.useSoftwareRenderer: false])

  private func encodeBgraToJpeg(
    data: Data,
    width: Int,
    height: Int,
    bytesPerRow: Int,
    quality: CGFloat,
    isFront: Bool
  ) -> Data? {
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    guard let cgImage = CGImage(
      width: width,
      height: height,
      bitsPerComponent: 8,
      bitsPerPixel: 32,
      bytesPerRow: bytesPerRow,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
      provider: provider,
      decode: nil,
      shouldInterpolate: false,
      intent: .defaultIntent
    ) else { return nil }

    // Render upright pixel orientation directly into JPEG (instead of relying on EXIF mirror tags)
    var orientedCi = CIImage(cgImage: cgImage)
    if width > height {
      // Landscape raw buffer while UI may be portrait; orient upright clockwise for AVCaptureVideoDataOutput
      orientedCi = orientedCi.oriented(.right)
    }
    guard let uprightCg = AppDelegate.sharedCiContext.createCGImage(orientedCi, from: orientedCi.extent) else {
      let image = UIImage(cgImage: cgImage)
      return image.jpegData(compressionQuality: quality)
    }
    let image = UIImage(cgImage: uprightCg, scale: 1.0, orientation: .up)
    return image.jpegData(compressionQuality: quality)
  }
}
