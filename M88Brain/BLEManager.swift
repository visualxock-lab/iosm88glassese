import Foundation
import CoreBluetooth

struct DiscoveredDevice: Identifiable {
    let id: UUID
    var name: String
    var rssi: Int
    var serviceUUIDs: [CBUUID]
    var alreadyConnected: Bool = false

    var families: [GlassesFamily] { Families.match(serviceUUIDs) }
    var looksLikeM88: Bool { name.uppercased().hasPrefix("M88") }
    var isCandidate: Bool { !families.isEmpty || looksLikeM88 }
}

struct CharacteristicInfo: Identifiable {
    let id: String
    let uuid: String
    let properties: String
}

struct ServiceInfo: Identifiable {
    let id: String
    let uuid: String
    let family: GlassesFamily?
    var characteristics: [CharacteristicInfo]
}

/// 읽기 전용 BLE 도구: 검색, 연결, 서비스/특성 목록 확인. 안경에 값을 쓰지 않습니다.
final class BLEManager: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    @Published var state = "블루투스 확인 중"
    @Published var isScanning = false
    @Published var devices: [DiscoveredDevice] = []
    @Published var connectionStatus = ""
    @Published var services: [ServiceInfo] = []
    @Published var connectedName = ""

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connected: CBPeripheral?
    private var pendingServices = 0
    private var scanToken = 0

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: 검색

    func startScan() {
        guard central.state == .poweredOn else {
            connectionStatus = state
            return
        }
        devices.removeAll()
        isScanning = true

        // 이미 iPhone에 연결된 안경(다른 앱이 붙잡고 있는 경우 포함)도 목록에 넣기
        for p in central.retrieveConnectedPeripherals(withServices: Families.knownServices) {
            peripherals[p.identifier] = p
            devices.append(DiscoveredDevice(id: p.identifier, name: p.name ?? "(이름 없음)", rssi: 0,
                                            serviceUUIDs: [], alreadyConnected: true))
        }

        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanToken += 1
        let token = scanToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, self.scanToken == token else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        guard isScanning else { return }
        central.stopScan()
        isScanning = false
    }

    // MARK: 연결

    func connect(_ id: UUID) {
        guard let p = peripherals[id] else { return }
        stopScan()
        if let old = connected, old.identifier != id {
            central.cancelPeripheralConnection(old)
        }
        services = []
        connected = p
        p.delegate = self
        connectedName = devices.first(where: { $0.id == id })?.name ?? (p.name ?? "")
        connectionStatus = "연결 중..."
        central.connect(p, options: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self = self, let c = self.connected, c.identifier == id, c.state == .connecting else { return }
            self.central.cancelPeripheralConnection(c)
            self.connectionStatus = "연결 시간 초과. Genimiro 앱을 완전히 종료하고 다시 해 보세요."
        }
    }

    func disconnect() {
        if let c = connected {
            central.cancelPeripheralConnection(c)
        }
        connected = nil
    }

    /// 복사·공유용 텍스트
    func reportText() -> String {
        var lines = ["기기: \(connectedName)", "상태: \(connectionStatus)", ""]
        for s in services {
            lines.append("[서비스] \(s.uuid)" + (s.family.map { "  <== \($0.name)" } ?? ""))
            for c in s.characteristics {
                lines.append("    [특성] \(c.uuid)  (\(c.properties))")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn: state = "블루투스 켜짐"
        case .poweredOff: state = "블루투스가 꺼져 있어요"
        case .unauthorized: state = "블루투스 권한이 없어요. 설정 > M88 Brain에서 허용해 주세요."
        case .unsupported: state = "이 기기는 BLE를 지원하지 않아요"
        default: state = "블루투스 준비 중"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        if rssi == 127 { return }  // 잘못된 값
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name ?? "(이름 없음)"
        var uuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        if let more = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] {
            uuids += more
        }
        peripherals[peripheral.identifier] = peripheral

        if let i = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            devices[i].rssi = rssi
            if advName != nil || devices[i].name == "(이름 없음)" { devices[i].name = name }
            for u in uuids where !devices[i].serviceUUIDs.contains(u) {
                devices[i].serviceUUIDs.append(u)
            }
        } else {
            devices.append(DiscoveredDevice(id: peripheral.identifier, name: name, rssi: rssi, serviceUUIDs: uuids))
        }
        devices.sort { a, b in
            if a.isCandidate != b.isCandidate { return a.isCandidate }
            return a.rssi > b.rssi
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == connected else { return }
        connectionStatus = "연결됨 · 서비스 읽는 중..."
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == connected else { return }
        connectionStatus = "연결 실패: \(error?.localizedDescription ?? "알 수 없는 오류")"
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == connected else { return }
        connectionStatus = "연결 끊김" + (error.map { ": \($0.localizedDescription)" } ?? "")
        connected = nil
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            connectionStatus = "서비스 읽기 실패: \(error.localizedDescription)"
            return
        }
        let list = peripheral.services ?? []
        services = list.enumerated().map { i, s in
            ServiceInfo(id: "\(i)-\(s.uuid.uuidString)", uuid: s.uuid.uuidString,
                        family: Families.family(for: s.uuid), characteristics: [])
        }
        pendingServices = list.count
        if list.isEmpty {
            connectionStatus = "서비스가 하나도 없어요"
        }
        for s in list {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = (service.characteristics ?? []).enumerated().map { i, c in
            CharacteristicInfo(id: "\(i)-\(c.uuid.uuidString)", uuid: c.uuid.uuidString,
                               properties: BLEManager.describe(c.properties))
        }
        if let i = services.firstIndex(where: { $0.uuid == service.uuid.uuidString && $0.characteristics.isEmpty }) {
            services[i].characteristics = chars
        }
        pendingServices -= 1
        if pendingServices <= 0 {
            let names = Array(Set(services.compactMap { $0.family?.name })).sorted()
            connectionStatus = names.isEmpty
                ? "확인 완료 · 알려진 계열과 일치하는 서비스가 없어요"
                : "확인 완료 · " + names.joined(separator: ", ")
        }
    }

    static func describe(_ p: CBCharacteristicProperties) -> String {
        var a: [String] = []
        if p.contains(.read) { a.append("READ") }
        if p.contains(.write) { a.append("WRITE") }
        if p.contains(.writeWithoutResponse) { a.append("WRITE_NR") }
        if p.contains(.notify) { a.append("NOTIFY") }
        if p.contains(.indicate) { a.append("INDICATE") }
        return a.isEmpty ? "-" : a.joined(separator: "/")
    }
}
