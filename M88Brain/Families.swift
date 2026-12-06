import CoreBluetooth

/// Genimiro 앱(안드로이드 1.0.66)과 DRLEE 앱에서 찾은 안경 계열별 BLE 서비스
struct GlassesFamily: Hashable {
    let key: String
    let name: String
    let note: String
}

enum Families {
    /// 키: CBUUID.uuidString (16비트는 "57FF"처럼 4자리, 128비트는 전체, 모두 대문자)
    static let byService: [String: GlassesFamily] = [
        "57FF": GlassesFamily(key: "HJT", name: "HJT(57FF) 계열",
                              note: "DRLEE 앱과 같은 구조예요. 사진·음성을 BLE로 직접 받을 수 있어요."),
        "6C657474-7563-6500-1000-800000000000": GlassesFamily(key: "SC", name: "SC 계열",
                              note: "사진을 BLE로 직접 받을 수 있어요."),
        "6C657474-7563-65A0-1000-800000000000": GlassesFamily(key: "SC", name: "SC 계열(데이터)",
                              note: "SC 계열의 사진·오디오 데이터 채널이에요."),
        "AA12": GlassesFamily(key: "Dh", name: "Dh 계열",
                              note: "사진은 Wi-Fi(HTTP)로 받아요. 실시간 영상 주소가 있어요."),
        "DF11": GlassesFamily(key: "DF", name: "DF 계열",
                              note: "사진은 Wi-Fi로 받아요."),
    ]

    /// 이미 연결된 기기를 찾을 때 쓰는 서비스 목록
    static let knownServices: [CBUUID] = byService.keys.map { CBUUID(string: $0) }

    static func family(for uuid: CBUUID) -> GlassesFamily? {
        byService[uuid.uuidString.uppercased()]
    }

    static func match(_ uuids: [CBUUID]) -> [GlassesFamily] {
        var seen = Set<String>()
        var result: [GlassesFamily] = []
        for u in uuids {
            if let f = family(for: u), !seen.contains(f.name) {
                seen.insert(f.name)
                result.append(f)
            }
        }
        return result
    }
}
