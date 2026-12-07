import Darwin
import Flutter
import Foundation

// This channel never derives OS privilege from a DSH permission preset.
// Root availability is established by the authenticated helper's status reply.
final class RootTerminalChannel: NSObject, FlutterStreamHandler {
  private let methods: FlutterMethodChannel
  private let events: FlutterEventChannel
  private let queue = DispatchQueue(label: "dsh.root-terminal")
  private var sink: FlutterEventSink?
  private var fd: Int32 = -1
  private var generation = 0
  private var buffer = Data()
  private var verified = false
  private var pending: [String: (FlutterResult, DispatchWorkItem)] = [:]

  init(messenger: FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(name: "dsh/root-terminal", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "dsh/root-terminal/events", binaryMessenger: messenger)
    super.init()
    methods.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      self.queue.async { self.handle(call, result) }
    }
    events.setStreamHandler(self)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    queue.async { self.disconnect("cancelled") }
    return nil
  }

  private func deliver(_ result: @escaping FlutterResult, _ value: Any?) {
    DispatchQueue.main.async { result(value) }
  }

  private func emit(_ event: [String: Any]) {
    DispatchQueue.main.async { [weak self] in self?.sink?(event) }
  }

  private func fail(_ result: @escaping FlutterResult, _ code: String) {
    deliver(result, FlutterError(code: code, message: "Root helper: \(code)", details: nil))
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    if call.method == "disconnect" {
      disconnect("disconnected")
      deliver(result, nil)
      return
    }
    guard ["status", "open", "input", "resize", "close"].contains(call.method) else {
      deliver(result, FlutterMethodNotImplemented)
      return
    }
    if call.method == "status" {
      do { try connect() } catch { fail(result, "unavailable"); return }
      let token = generation
      request("version", args: [:]) { [weak self] version in
        guard let self else { return }
        self.queue.async {
          guard self.generation == token else { self.fail(result, "connection_lost"); return }
          guard let version = version as? [String: Any], version["protocol"] as? Int == 1 else {
            self.disconnect("protocol_mismatch")
            self.fail(result, "protocol_mismatch")
            return
          }
          self.request("status", args: [:]) { [weak self] status in
            guard let self else { return }
            self.queue.async {
              guard self.generation == token else { self.fail(result, "connection_lost"); return }
              guard let status = status as? [String: Any],
                status["authenticated"] as? Bool == true, status["euid"] as? Int == 0 else {
                self.disconnect("not_authorized")
                self.fail(result, "not_authorized")
                return
              }
              self.verified = true
              self.deliver(result, status)
            }
          }
        }
      }
      return
    }
    guard verified, fd >= 0 else { fail(result, "not_verified"); return }
    let keys: Set<String>
    switch call.method {
    case "open": keys = ["rows", "cols"]
    case "input": keys = ["session", "data"]
    case "resize": keys = ["session", "rows", "cols"]
    default: keys = ["session"]
    }
    guard Set(args.keys).isSubset(of: keys) else { fail(result, "invalid_arguments"); return }
    request(call.method, args: args, result: result)
  }

  private func connect() throws {
    if fd >= 0 { return }
    let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard socketFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array("/var/run/dsh-root-helper.sock".utf8CString)
    withUnsafeMutableBytes(of: &address.sun_path) { bytes in
      for (index, byte) in path.enumerated() { bytes[index] = UInt8(bitPattern: byte) }
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else {
      let code = errno
      Darwin.close(socketFD)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
    // A world-writable socket path must never let a mobile process impersonate root.
    var peerUID: uid_t = 0
    var peerGID: gid_t = 0
    guard getpeereid(socketFD, &peerUID, &peerGID) == 0, peerUID == 0 else {
      Darwin.close(socketFD)
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
    }
    var noSignal: Int32 = 1
    setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    fd = socketFD
    generation += 1
    let token = generation
    // The reader owns a duplicate so a queued stale reader never observes a reused fd.
    let reader = Darwin.dup(socketFD)
    guard reader >= 0 else { disconnect("unavailable"); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      defer { Darwin.close(reader) }
      var bytes = [UInt8](repeating: 0, count: 16384)
      while true {
        let count = Darwin.read(reader, &bytes, bytes.count)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else {
          self?.queue.async { [weak self] in
            guard let self, self.generation == token else { return }
            self.disconnect("connection_lost")
          }
          return
        }
        let data = Data(bytes.prefix(count))
        self?.queue.async { [weak self] in
          guard let self, self.generation == token else { return }
          self.receive(data)
        }
      }
    }
  }

  private func request(_ op: String, args: [String: Any], result: @escaping FlutterResult) {
    guard fd >= 0 else { fail(result, "unavailable"); return }
    let id = UUID().uuidString
    var message = args
    message["id"] = id
    message["op"] = op
    guard var data = try? JSONSerialization.data(withJSONObject: message), data.count <= 65536 else {
      fail(result, "invalid_arguments"); return
    }
    data.append(10)
    let deadline = DispatchWorkItem { [weak self] in
      guard let self, self.pending[id] != nil else { return }
      self.disconnect("timeout")
    }
    pending[id] = (result, deadline)
    queue.asyncAfter(deadline: .now() + 5, execute: deadline)
    let success = data.withUnsafeBytes { raw -> Bool in
      var sent = 0
      while sent < raw.count {
        let count = Darwin.write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
        if count < 0 && errno == EINTR { continue }
        if count <= 0 { return false }
        sent += count
      }
      return true
    }
    if !success { disconnect("write_failed") }
  }

  private func receive(_ data: Data) {
    buffer.append(data)
    while let end = buffer.firstIndex(of: 10) {
      let line = buffer[..<end]
      guard line.count <= 65536,
        let object = try? JSONSerialization.jsonObject(with: Data(line)),
        let message = object as? [String: Any] else { disconnect("invalid_response"); return }
      buffer.removeSubrange(...end)
      if let id = message["id"] as? String, let (result, timeout) = pending.removeValue(forKey: id) {
        timeout.cancel()
        if message["ok"] as? Bool == true { deliver(result, message) }
        else { fail(result, message["error"] as? String ?? "helper_error") }
      } else if let event = message["event"] as? String, ["output", "exit"].contains(event) {
        emit(message)
      } else { disconnect("invalid_response"); return }
    }
    if buffer.count > 65536 { disconnect("invalid_response") }
  }

  private func disconnect(_ code: String) {
    generation += 1
    verified = false
    if fd >= 0 { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd); fd = -1 }
    buffer.removeAll()
    let waiting = pending
    pending.removeAll()
    for (_, (result, timer)) in waiting { timer.cancel(); fail(result, code) }
    emit(["event": "disconnected", "error": code])
  }
}
