import Foundation
@testable import PranaKit

/// A Prana unit that lives in the test process: `PranaClient` talks to it through
/// `URLProtocol`, so nothing touches the network. It copies the office unit's
/// quirks (Prana 150, fw 49) the same way `scripts/fake-units.py` does; keep the
/// two in step with the API notes in DOCUMENTATION.md.
final class FakeUnit: @unchecked Sendable {
    let host: String
    private let lock = NSLock()
    private var state: [String: Any] = [
        "extract": ["speed": 2, "is_on": true, "max_speed": 60],
        "supply": ["speed": 2, "is_on": true, "max_speed": 60],
        "bounded": ["speed": 2, "is_on": true, "max_speed": 60],
        "bound": true, "heater": false, "auto": false, "auto_plus": false,
        "night": false, "boost": false, "winter": false,
        "inside_temperature": 215, "outside_temperature_2": 80,
        "humidity": 45, "air_pressure": 728, "brightness": 3,
    ]
    private var log: [String] = []
    private var drops = 0
    private var offline = false

    init() {
        host = "unit-\(UUID().uuidString.lowercased()).test"
        Self.register(self)
    }

    /// A client that reaches this unit, or any other `FakeUnit`, by host.
    static func client(host: String) throws -> PranaClient {
        try PranaClient(host: host, timeout: 2, protocolClasses: [FakeUnitProtocol.self])
    }

    // MARK: Test controls

    /// Every request received: "GET /getState", "POST /setSwitch auto=false".
    var requests: [String] { lock.withLock { log } }
    /// The commands alone, without "POST ": "/setSpeed bounded=30".
    var commands: [String] {
        requests.filter { $0.hasPrefix("POST ") }.map { String($0.dropFirst(5)) }
    }
    var reads: Int { requests.filter { $0 == "GET /getState" }.count }

    /// Fail the next `count` requests the way a dropped connection does.
    func drop(next count: Int) { lock.withLock { drops = count } }
    func setOffline(_ value: Bool) { lock.withLock { offline = value } }

    func set(_ key: String, _ value: Bool) { lock.withLock { state[key] = value } }
    func flag(_ key: String) -> Bool { lock.withLock { state[key] as? Bool ?? false } }
    func speed(_ fan: String) -> Int { lock.withLock { self.fan(fan)["speed"] as? Int ?? 0 } }
    func setSpeed(_ level: Int) {
        lock.withLock { for name in ["bounded", "supply", "extract"] { update(name) { $0["speed"] = level } } }
    }

    // MARK: The unit

    /// nil means the request was dropped.
    fileprivate func respond(method: String, path: String, body: Data?) -> (status: Int, json: Any)? {
        lock.withLock {
            let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
            log.append(method == "GET" ? "GET \(path)" : "POST \(path) \(Self.describe(path, json))")
            if offline { return nil }
            if drops > 0 {
                drops -= 1
                return nil
            }
            switch (method, path) {
            case ("GET", "/getState"):
                return (200, state)
            case ("GET", "/info"):
                return (200, ["manufactureId": "FAKE", "isValid": true, "fwVersion": 49,
                              "pranaModel": 2, "pranaSubtype": 0, "label": "Fake             "])
            case ("POST", _):
                switch command(path, json) {
                case true?: return (200, ["result": "ok"])
                case false?: return (400, ["result": "error"])
                case nil: return (404, ["error": "not found"])
                }
            default:
                return (404, ["error": "not found"])
            }
        }
    }

    private static func describe(_ path: String, _ body: [String: Any]) -> String {
        switch path {
        case "/setSpeed": "\(body["fanType"] ?? "?")=\(body["speed"] ?? "?")"
        case "/setSpeedIsOn": "\(body["fanType"] ?? "?")=\(body["value"] as? Bool ?? false)"
        case "/setSwitch": "\(body["switchType"] ?? "?")=\(body["value"] as? Bool ?? false)"
        case "/setBrightness": "\(body["brightness"] ?? "?")"
        default: ""
        }
    }

    private func fan(_ name: String) -> [String: Any] { state[name] as? [String: Any] ?? [:] }
    private func update(_ name: String, _ change: (inout [String: Any]) -> Void) {
        var f = fan(name)
        change(&f)
        state[name] = f
    }
    private func on(_ key: String) -> Bool { state[key] as? Bool ?? false }

    private func endModes() {
        state["auto"] = false
        state["auto_plus"] = false
        state["boost"] = false
        let one = { (name: String) in self.fan(name)["speed"] as? Int == 1 }
        state["night"] = on("bound") ? one("bounded") : (one("supply") && one("extract"))
    }

    /// true: done (or silently ignored). false: malformed. nil: no such path.
    private func command(_ path: String, _ body: [String: Any]) -> Bool? {
        let fans = ["bounded", "supply", "extract"]
        switch path {
        case "/setSpeed":
            guard let raw = body["speed"] as? Int, let type = body["fanType"] as? String,
                  (1...6).contains(raw / 10), fans.contains(type) else { return false }
            for name in type == "bounded" ? fans : [type] { update(name) { $0["speed"] = raw / 10 } }
            endModes() // any speed change ends Auto, Auto+ and Boost
            return true

        case "/setSpeedIsOn":
            guard let value = body["value"] as? Bool, let type = body["fanType"] as? String,
                  fans.contains(type) else { return false }
            if on("auto") || on("auto_plus") {
                // Blocked, but still "ok". bounded off flips only its own reading.
                if type == "bounded", !value { update("bounded") { $0["is_on"] = false } }
                return true
            }
            if type == "bounded" {
                state["night"] = value ? fan("bounded")["speed"] as? Int == 1 : false
                if !value { state["boost"] = false }
            }
            state["bound"] = type == "bounded"
            for name in type == "bounded" ? fans : [type] { update(name) { $0["is_on"] = value } }
            return true

        case "/setSwitch":
            guard let key = body["switchType"] as? String, var value = body["value"] as? Bool,
                  ["bound", "heater", "night", "boost", "auto", "auto_plus", "winter"].contains(key)
            else { return false }
            if key == "auto_plus" || key == "winter" { value = !on(key) } // these toggle
            if key == "bound", value, on("auto") || on("auto_plus") { return true } // ignored
            if key == "night" || key == "boost", !value { return true } // ignored
            state[key] = value
            switch key {
            case "auto_plus" where value:
                state["bound"] = false
                state["auto"] = false
                state["boost"] = false
            case "auto":
                state["auto_plus"] = false
                if value { state["boost"] = false }
            case "boost":
                state["bound"] = true
                for name in fans { update(name) { $0["speed"] = 6 } }
                state["auto"] = false
                state["auto_plus"] = false
                state["night"] = false
            case "winter":
                state["heater"] = value
            default:
                break
            }
            return true

        case "/setBrightness":
            guard let raw = body["brightness"] as? Int else { return false }
            if let level = Brightness.rawValues.firstIndex(of: raw) { state["brightness"] = level }
            return true

        default:
            return nil
        }
    }

    // MARK: Registry

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: FakeUnit] = [:]

    private static func register(_ unit: FakeUnit) {
        registryLock.withLock { registry[unit.host] = unit }
    }

    fileprivate static func unit(host: String?) -> FakeUnit? {
        registryLock.withLock { host.flatMap { registry[$0] } }
    }
}

final class FakeUnitProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let unit = FakeUnit.unit(host: url.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        guard let reply = unit.respond(method: request.httpMethod ?? "GET", path: url.path, body: Self.body(of: request)),
              let data = try? JSONSerialization.data(withJSONObject: reply.json),
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// URLSession hands a protocol the body as a stream, never as `httpBody`.
    private static func body(of request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
