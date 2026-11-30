import Foundation

/// One synthetic wire fixture is shared by unit tests and the optional visual acceptance server.
enum Fixtures {
    static let token = Data((0..<32).map(UInt8.init)).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    private static let values: [String: Data] = {
        let url = Bundle.module.url(forResource: "wire-v2", withExtension: "json")!
        let objects = try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        return objects.mapValues { try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
    }()
    private static func json(_ name: String) -> String {
        String(data: values[name]!, encoding: .utf8)!
    }
    static let status = json("status")
    static let overview = json("overview")
    static let days = json("days")
    static let catalog = json("catalog")
    static let trend = json("trend")
    static let samples = json("samples")
    static let sleep = json("sleep")
    static let workouts = json("workouts")
    static let pipeline = json("pipeline")
    static let audit = json("audit")
    static func data(_ text: String) -> Data { Data(text.utf8) }
}
