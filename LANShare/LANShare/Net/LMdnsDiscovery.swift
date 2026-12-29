import Foundation
import Darwin
import UIKit

/// mDNS / DNS-SD 设备发现 (Android: service/discovery/NsdDiscoverer.java)
/// 与 Android 注册同一个服务类型 `_lanshare._tcp`，TXT 记录键名完全一致：
/// uuid / name(URL 编码) / ver / mode。
final class LMdnsDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private static let serviceType = "_lanshare._tcp."
    private static let domain = "local."
    private static let namePrefix = "LANShare-"

    private weak var deviceManager: DeviceManager?
    private var published: NetService?
    private var browser: NetServiceBrowser?
    /// 服务名 -> 已解析设备地址，用于 didRemove 精确剔除
    private var discovered: [String: String] = [:]
    private let gate = NSLock()
    private var mode: DiscoveryMode = .hybrid
    private var running = false
    private var publishRetryCount = 0
    private var retryWorkItem: DispatchWorkItem?
    private static let maxPublishRetries = 3

    init(deviceManager: DeviceManager) {
        self.deviceManager = deviceManager
        super.init()
    }

    // MARK: - 生命周期

    func start(mode: DiscoveryMode) {
        self.mode = mode
        guard mode.useMdns else { return }
        running = true
        publishRetryCount = 0
        retryWorkItem?.cancel()
        retryWorkItem = nil
        publishSelf()
        browseOthers()
    }

    func stop() {
        running = false
        retryWorkItem?.cancel()
        retryWorkItem = nil
        publishRetryCount = 0
        if let published {
            published.stopMonitoring()
            published.stop()
        }
        published = nil
        browser?.stop()
        browser = nil
        gate.lock()
        let addresses = Array(discovered.values)
        discovered.removeAll()
        gate.unlock()
        // 只移除由 mDNS 发现的设备，避免误删 UDP 发现的同网段设备
        for address in addresses {
            if let device = deviceManager?.device(for: address), !device.canRemove {
                deviceManager?.removeDevice(address)
            }
        }
    }

    /// 设置变化后立刻生效（无需重启服务）
    func applyMode(_ newMode: DiscoveryMode) {
        let wasActive = running && mode.useMdns
        mode = newMode
        if newMode.useMdns && !wasActive {
            start(mode: newMode)
        } else if !newMode.useMdns && wasActive {
            stop()
        }
    }

    // MARK: - 注册本机

    private func publishSelf() {
        guard running, let manager = deviceManager else { return }
        let port = Int32(LSettings.shared.tcpPort)
        let uuid = LSettings.shared.uniqueUUid
        let service = NetService(domain: Self.domain, type: Self.serviceType,
                                 name: Self.namePrefix + uuid, port: port)
        let txt = Self.encodeTXT([
            "uuid": uuid,
            "name": Self.urlEncode(LSettings.shared.devName),
            "ver": String(LConst.dataVersion),
            "mode": String(LSelfDeviceType.value),
        ])
        service.setTXTRecord(txt)
        service.delegate = self
        published = service
        service.publish()
        LLog.debug("mDNS service published: \(service.name) port=\(port)")
    }

    func netServiceWillPublish(_ sender: NetService) {}

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        LLog.error("mDNS publish failed: code=\(code)")
        guard running else { return }
        // 发布失败时同步立刻重试会因持续失败造成无限递归爆栈；
        // 改为异步延迟、限次重试（服务冲突时追加后缀，与 Android nameSuffix 行为一致）
        guard publishRetryCount < Self.maxPublishRetries else {
            LLog.error("mDNS publish: give up after \(publishRetryCount) retries (code=\(code))")
            return
        }
        publishRetryCount += 1
        let attempt = publishRetryCount
        let retryWork = DispatchWorkItem { [weak self] in
            guard let self, self.running else { return }
            let suffix = Int.random(in: 1000...9999)
            let retry = NetService(domain: Self.domain, type: Self.serviceType,
                                   name: "\(Self.namePrefix)\(LSettings.shared.uniqueUUid)-\(suffix)",
                                   port: Int32(LSettings.shared.tcpPort))
            retry.setTXTRecord(sender.txtRecordData() ?? Data())
            retry.delegate = self
            self.published = retry
            retry.publish()
            LLog.debug("mDNS publish retry #\(attempt) (code=\(code))")
        }
        retryWorkItem?.cancel()
        retryWorkItem = retryWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: retryWork)
    }

    func netServiceDidPublish(_ sender: NetService) {
        LLog.debug("mDNS published OK: \(sender.name)")
    }

    func netServiceWillResolve(_ sender: NetService) {}

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        LLog.debug("mDNS resolve failed: \(sender.name) \(errorDict)")
    }

    // MARK: - 发现对端

    private func browseOthers() {
        guard running else { return }
        let browser = NetServiceBrowser()
        browser.delegate = self
        browser.searchForServices(ofType: Self.serviceType, inDomain: Self.domain)
        self.browser = browser
    }

    func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {}

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        LLog.error("mDNS browse failed: \(errorDict)")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService,
                           moreComing: Bool) {
        guard running else { return }
        // 避免 NetService 被释放导致回调丢失
        service.delegate = self
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService,
                           moreComing: Bool) {
        gate.lock()
        let address = discovered.removeValue(forKey: service.name)
        gate.unlock()
        if let address, let device = deviceManager?.device(for: address), !device.canRemove {
            deviceManager?.removeDevice(address)
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard running, let manager = deviceManager else { return }
        let txt = Self.decodeTXT(sender.txtRecordData() ?? Data())
        let uuid = txt["uuid"] ?? ""
        // 排除自己
        if !uuid.isEmpty, uuid == LSettings.shared.uniqueUUid { return }
        guard let ip = Self.ipAddress(from: sender.addresses), !ip.isEmpty else { return }
        let port = sender.port > 0 ? Int32(sender.port) : Int32(LSettings.shared.tcpPort)
        let address = "\(ip):\(port)"
        let serviceName = sender.name.starts(with: Self.namePrefix)
            ? String(sender.name.dropFirst(Self.namePrefix.count)) : ""
        let finalUuid = uuid.isEmpty ? serviceName : uuid
        if finalUuid.isEmpty || finalUuid == LSettings.shared.uniqueUUid { return }

        let device = Device(devName: Self.urlDecode(txt["name"]) ?? "LANShare",
                            devIP: ip, devPort: port)
        device.uniqueUUid = finalUuid
        device.devMode = Int32(txt["mode"] ?? "") ?? DevMode.android.rawValue
        device.dataVersion = Int32(txt["ver"] ?? "") ?? Int32(LConst.dataVersion)
        device.isIPv4 = !ip.contains(":")
        device.setTime = Int64(Date().timeIntervalSince1970 * 1000)
        // 生命周期由 mDNS 的 didRemove 管理，不走 UDP 20 秒超时剔除
        device.canRemove = false
        gate.lock()
        discovered[sender.name] = address
        gate.unlock()
        manager.addDevice(device)
    }

    // MARK: - TXT 编解码

    private static func encodeTXT(_ dict: [String: String]) -> Data {
        var out = Data()
        for (key, value) in dict {
            let entry = Data("\(key)=\(value)".utf8)
            guard entry.count <= 255 else { continue }
            out.append(UInt8(entry.count))
            out.append(entry)
        }
        // 空 TXT 记录至少要有 1 字节 0x00
        if out.isEmpty { out.append(0) }
        return out
    }

    private static func decodeTXT(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        var i = 0
        while i < data.count {
            let len = Int(data[i])
            i += 1
            if len == 0 { break }
            guard i + len <= data.count else { break }
            let entry = String(decoding: data[i..<(i + len)], as: UTF8.self)
            i += len
            if let eq = entry.firstIndex(of: "=") {
                result[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
            }
        }
        return result
    }

    private static func urlEncode(_ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private static func urlDecode(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text.removingPercentEncoding?.replacingOccurrences(of: "+", with: " ") ?? text
    }

    /// 从 NetService.addresses 中取 IPv4（优先）或 IPv6 字符串
    private static func ipAddress(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        var ipv6: String?
        for address in addresses {
            var buffer = [UInt8](repeating: 0, count: 64)
            let result = address.withUnsafeBytes { raw -> UnsafePointer<CChar>? in
                guard let base = raw.baseAddress else { return nil }
                let family = base.load(as: UInt8.self)
                switch family {
                case UInt8(AF_INET):
                    return inet_ntop(AF_INET, base.advanced(by: 4), &buffer,
                                     socklen_t(INET_ADDRSTRLEN))
                case UInt8(AF_INET6):
                    return inet_ntop(AF_INET6, base.advanced(by: 8), &buffer,
                                     socklen_t(INET6_ADDRSTRLEN))
                default:
                    return nil
                }
            }
            guard let result else { continue }
            let ip = String(cString: result)
            if ip.contains(":") { ipv6 = ip } else { return ip }
        }
        return ipv6
    }
}
